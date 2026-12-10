import Bytes
public import Disk
import Foundation
public import Native7z
public import NativeAEA
import NativeMacEncodings
public import NativeRar
public import NativeZip
public import System

/// How an archive is extracted: the same choices for every format, with ZIP's own in ``zip`` and the Apple formats'
/// reading in ``read``.
public struct ArchiveOptions: Sendable {
    public init() {}

    /// Disk's: writers, file system width, progress, and what happens to an entry whose name the archive already used
    /// (`duplicates`: here `.fail` by default, as ``existingItems``; Archive Utility's expansion keeps the first, `-d
    /// --overwrite` the last). (Every format stops at its first failure: its `stopsOnFirstFailure` isn't used.)
    public var disk = Self.defaultDisk
    /// What happens to an item already where an entry goes: fail (the default, as `aa extract`), replace, or skip.
    /// (ZIP has no failing policy of its own: `.fail` skips the entry and reports it as a failure.)
    public var existingItems = ExistingItemPolicy.fail
    /// How files are stored: as the archive asks (APFS compression for the Apple formats), or not.
    public var diskCompression = DiskCompressionMode.archived
    /// Restore owners and groups (as root).
    public var restoresOwnership = false
    /// Keep setuid, setgid, and sticky bits (ZIP clears them unless asked, as Info-ZIP does; the Apple formats keep
    /// them, as `aa extract` does).
    public var keepsSpecialBits = false
    /// Archive Utility's choices, which the app makes: the archive's entry for its root sets the folder's mode and
    /// times, a `.xip`'s directories get their recorded times, a ZIP's symbolic links their times, and ZIP names are
    /// written decomposed (Info-ZIP and `aa extract` do none of these).
    public var archiveUtility = false
    /// How the Apple formats' segments and blocks are read and checked.
    public var read = AEAReadOptions()
    /// ZIP's own choices (junking paths, lowercasing, freshen and update, timestamps). Its password, progress, writers,
    /// and overwrite policy come from the archive and the options above.
    public var zip = ZipExtractionOptions()

    /// Disk's defaults, with an archive's own duplicates failing as items already there do.
    private static var defaultDisk: ExtractionSettings {
        var settings = ExtractionSettings()
        settings.duplicates = .fail
        return settings
    }
}

/// What an extraction did, whatever the format.
public struct ArchiveSummary: Sendable {
    public var entries = 0
    public var files = 0
    public var directories = 0
    public var symbolicLinks = 0
    /// Names made as hard links (and copies, on volumes without them: ``shortfalls``).
    public var hardLinks = 0
    /// Bytes of file contents (before any compression on disk).
    public var fileBytes = 0
    /// What the volume couldn't hold (Disk's `VolumeShortfalls`).
    public var shortfalls = VolumeShortfalls()
    /// Entries recorded as failed without stopping, in order: a ZIP's or a 7z's; the Apple formats' only with Disk's
    /// `stopsOnFirstFailure` off (otherwise they throw their first failure once everything else is extracted).
    public var failures: [ArchiveFailure] = []
    /// Entries dropped because an earlier one had their name (`duplicates` `.keepFirst`: Archive Utility's rule).
    public var duplicatesDropped = 0
    /// The archive's top-level names, as Archive Utility counts them to choose one item or a folder; `nil` where the
    /// format doesn't say (the folder is then decided from what's on disk).
    public var topLevelNames: TopLevelNames?
    public var seconds = 0.0

    public init() {}
}

/// An entry that failed, and why.
public struct ArchiveFailure: Sendable, CustomStringConvertible {
    /// Its path, relative to the destination.
    public var path: String
    public var error: ArchiveError

    public var description: String { "\(path): \(error)" }
}

/// An archive's entry, for listing.
package struct ArchiveEntry: Sendable {
    package enum Kind: Sendable, Hashable {
        case file, directory, symbolicLink, hardLink, other
    }

    package var path: String
    package var kind: Kind
    /// A file's size (0 otherwise).
    package var size: Int
    package var linkTarget: String?
    package var modificationTime: Date?
}

/// An archive opened and ready to extract, list, or verify, whatever its format: its directory or prologue read, its
/// keys accepted. Close it when done with it (the Apple formats keep their file open).
///
/// ```swift
/// let archive = try Archive.open(path, credentials: credentials)     // .credential(request) if it needs one
/// defer { archive.close() }
/// let summary = try await archive.extract(into: destination, options: options)
/// ```
package struct Archive: Sendable {
    /// The format's reader, for what only one format does (an `.aea`'s info and decryption, a ZIP's comment).
    package enum Reader: Sendable {
        case zip(ZipArchive, password: String?)
        case appleEncryptedArchive(AEAArchive)
        case appleArchive(AppleArchiveFile)
        case xip(XIPArchive)
        case compressedFile(CompressedFile)
        /// A tar or cpio archive, plain or compressed.
        case stream(StreamArchive)
        /// A classic Mac encoding: MacBinary, BinHex, uuencode, AppleSingle.
        case macEncoded(MacEncodedFile)
        /// 7z, opened with the password it needs (if it's encrypted).
        case sevenZip(SevenZipArchive, password: String?)
        /// RAR (RAR5), any volume of a set opened as the set.
        case rar(RarArchive)
    }

    package let path: FilePath
    package let reader: Reader

    /// An archive from a reader the caller opened (a tool with keys `open(_:credentials:)` doesn't take: a
    /// recipient's private key, a key from a server).
    package init(path: FilePath, reader: Reader) {
        self.path = path
        self.reader = reader
    }

    package var format: ArchiveFormat {
        switch reader {
        case .zip: .zip
        case .appleEncryptedArchive: .appleEncryptedArchive
        case .appleArchive: .appleArchive
        case .xip: .xip
        case .compressedFile: .compressedFile
        case let .stream(archive): archive.kind == .tar ? .tar : .cpio
        case let .macEncoded(file): .macEncoded(file.format)
        case .sevenZip: .sevenZip
        case .rar: .rar
        }
    }

    /// What a single compressed file decodes to, as `gunzip` and Archive Utility name it: its name less its
    /// compression's extension (`notes.txt.gz` → `notes.txt`), a compressed tar's short forms becoming `.tar`
    /// (`site.tgz` → `site.tar`), and a name without a known extension given `.out` (`data` → `data.out`).
    package static func decompressedName(for path: FilePath) -> String {
        guard let name = path.lastComponent else { return "Decompressed" }
        guard let ext = name.extension?.lowercased(), ArchiveFormat.compressedExtensions.contains(ext), !name.stem.isEmpty else {
            return name.string + ".out"
        }
        // A stem that can't name an item (`..gz`, `...gz`): the whole name, as Archive Utility names it (made unique
        // beside the archive: `..gz 2`).
        if name.stem == "." || name.stem == ".." { return name.string }
        return ["tgz", "taz", "tbz", "tbz2", "txz", "tzst", "tz"].contains(ext) ? name.stem + ".tar" : name.stem
    }

    /// Opens `path` with what the user has entered: before anything is extracted, an archive that needs a password or
    /// key (or got a wrong one) throws ``ArchiveError/credential(_:)``.
    ///
    /// - ZIP: a password if any entry is encrypted, checked against the first one (its check bytes, or AES's
    ///   verification value).
    /// - `.aea`: profile 0 (signed, Xcode's) needs nothing, or the signer's public key when there's no certificate
    ///   chain; profiles 1 and 2 the symmetric key; profile 5 the password. Profiles 3 and 4 (a recipient's private
    ///   key) are ``ArchiveError/unsupported(_:)`` here (a tool opens them itself: ``init(path:reader:)``).
    /// - `.xip`: its signature checked against its certificate chain.
    package static func open(_ path: FilePath, credentials: ArchiveCredentials = .init()) throws(ArchiveError) -> Archive {
        guard let format = try ArchiveFormat(detecting: path) else {
            throw .unrecognizedFormat(path.lastComponent?.string ?? path.string)
        }
        switch format {
        case .zip: return try openZip(path, credentials: credentials)
        case .appleEncryptedArchive: return try Archive(path: path, reader: .appleEncryptedArchive(openEncryptedArchive(path, credentials: credentials)))
        case .appleArchive:
            do throws(AEAError) { return try Archive(path: path, reader: .appleArchive(AppleArchiveFile(path: path))) } catch { throw .appleArchive(error) }
        case .xip:
            do throws(AEAError) { return try Archive(path: path, reader: .xip(XIPArchive(path: path))) } catch { throw .appleArchive(error) }
        case .compressedFile:
            // A compressed tar or cpio (by its first decoded bytes) is extracted as the archive it holds.
            if let archive = try? StreamArchive(path: path) { return Archive(path: path, reader: .stream(archive)) }
            do throws(AEAError) { return try Archive(path: path, reader: .compressedFile(CompressedFile(path: path))) } catch { throw .appleArchive(error) }
        case .tar, .cpio:
            do throws(AEAError) { return try Archive(path: path, reader: .stream(StreamArchive(path: path))) } catch { throw .appleArchive(error) }
        case .macEncoded:
            do throws(MacEncodingError) { return try Archive(path: path, reader: .macEncoded(MacEncodedFile(path: path))) } catch { throw .macEncoding(error) }
        case .sevenZip:
            return try openSevenZip(path, credentials: credentials)
        case .rar:
            return try openRar(path)
        case .xar:
            throw .unsupported("“\(path.lastComponent?.string ?? path.string)”, a XAR archive (a package, not a .xip),")
        }
    }

    private static func openZip(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive {
        let zip: ZipArchive
        do throws(ZipError) {
            zip = try ZipArchive(path: path)
        } catch {
            throw .zip(error)
        }
        let password = credentials[.password]
        // A file's: a directory flagged encrypted has no encryption header to check against.
        guard let encrypted = zip.entries.first(where: { $0.isEncrypted && $0.kind != .directory }) else {
            return Archive(path: path, reader: .zip(zip, password: password))
        }
        guard let password else { throw .credential(CredentialRequest(kind: .password)) }
        // As nunzip checks before it extracts. Entries may use different passwords: one that fails later asks again
        // (`extract`).
        guard zip.passwordMatches(password, for: encrypted) else { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        return Archive(path: path, reader: .zip(zip, password: password))
    }

    /// 7z: an encrypted header needs the password to open (a wrong one fails its decoding or CRC); encrypted data alone
    /// opens without one, and is asked for before anything is extracted, checked against the first encrypted folder.
    private static func openSevenZip(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive {
        let password = credentials[.password]
        let archive: SevenZipArchive
        do throws(SevenZipError) {
            archive = try SevenZipArchive(path: path, password: password)
        } catch {
            switch error {
            case .passwordRequired: throw .credential(CredentialRequest(kind: .password))
            case .incorrectPassword: throw .credential(CredentialRequest(kind: .password, isRetry: true))
            default: throw .sevenZip(error)
            }
        }
        if archive.hasEncryptedData {
            guard password != nil else { throw .credential(CredentialRequest(kind: .password)) }
            // What isn't about the password (a method this reader lacks) is said as itself, not as a wrong password.
            let matches: Bool?
            do throws(SevenZipError) {
                matches = try archive.checkPassword()
            } catch {
                throw .sevenZip(error)
            }
            if matches == false { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        }
        return Archive(path: path, reader: .sevenZip(archive, password: password))
    }

    /// RAR: the set of the volume opened (every volume found and read). Encrypted archives, headers or data, can't be
    /// decrypted yet: unsupported, not a password to ask for.
    private static func openRar(_ path: FilePath) throws(ArchiveError) -> Archive {
        let name = path.lastComponent?.string ?? path.string
        let archive: RarArchive
        do throws(RarError) {
            archive = try RarArchive(path: path)
        } catch {
            if case .passwordRequired = error { throw .unsupported("“\(name)”, an encrypted RAR archive,") }
            throw .rar(error)
        }
        if archive.hasEncryptedData { throw .unsupported("“\(name)”, an encrypted RAR archive,") }
        return Archive(path: path, reader: .rar(archive))
    }

    private static func openEncryptedArchive(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> AEAArchive {
        let profile: AEAProfile
        do throws(AEAError) { profile = try AEAArchive.profile(at: path) } catch { throw .appleArchive(error) }
        var decryptionKey: AEADecryptionKey?
        var decryptionKind: CredentialKind?
        switch profile {
        case .signed:
            break
        case .symmetric, .symmetricSigned:
            guard let text = credentials[.key] else { throw .credential(CredentialRequest(kind: .key)) }
            // Text that isn't a 32-byte key in hex or base64: ask again.
            guard case let .symmetric(key)? = try? AEADecryptionKey.symmetric(text: text), key.count == 32 else {
                throw .credential(CredentialRequest(kind: .key, isRetry: true))
            }
            decryptionKey = .symmetric(key)
            decryptionKind = .key
        case .scrypt:
            guard let password = credentials[.password] else { throw .credential(CredentialRequest(kind: .password)) }
            decryptionKey = .password(Array(password.utf8))
            decryptionKind = .password
        case .ecdhe, .ecdheSigned:
            throw .unsupported("An archive encrypted for a recipient’s private key")
        }
        var signingKey = AEASigningKey.certificateChain
        if let text = credentials[.signingPublicKey] {
            guard let key = try? AEASigningKey.publicKey(text: text) else { throw .credential(CredentialRequest(kind: .signingPublicKey, isRetry: true)) }
            signingKey = key
        }
        do throws(AEAError) {
            return try AEAArchive(path: path, signingKey: signingKey, decryptionKey: decryptionKey)
        } catch {
            switch error {
            case .untrustedSigningKey where profile.isSigned && credentials[.signingPublicKey] == nil:
                // No certificate chain to take the signer from (or one that doesn't lead to Apple's root).
                throw .credential(CredentialRequest(kind: .signingPublicKey))
            case .invalidSignature where credentials[.signingPublicKey] != nil:
                throw .credential(CredentialRequest(kind: .signingPublicKey, isRetry: true))
            case .incorrectKey:
                // The root header's MAC (or the encrypted signature's): the first thing a wrong key or password fails.
                if let decryptionKind { throw .credential(CredentialRequest(kind: decryptionKind, isRetry: true)) }
                throw .appleArchive(error)
            default:
                throw .appleArchive(error)
            }
        }
    }

    /// Closes the archive's file once it's read: the Apple formats keep a descriptor open from opening to here (a ZIP
    /// is a mapping, released with the last copy of its reader). Safe to call more than once.
    package func close() {
        switch reader {
        case .zip: break
        case let .appleEncryptedArchive(archive): archive.close()
        case let .appleArchive(archive): archive.close()
        case let .xip(archive): archive.close()
        case let .compressedFile(file): file.close()
        case let .stream(archive): archive.close()
        case let .macEncoded(file): file.close()
        case let .sevenZip(archive, _): archive.close()
        case let .rar(archive): archive.close()
        }
    }

    // MARK: Extracting

    /// Extracts everything into `destination` (a directory the caller opened: a staging directory an app publishes),
    /// with the format's policies on a duplicate of its descriptor. Everything extracted gets the destination's
    /// quarantine.
    @concurrent
    package func extract(into destination: Destination, options: ArchiveOptions = .init()) async throws(ArchiveError) -> ArchiveSummary {
        switch reader {
        case let .zip(zip, password):
            try await Self.extractZip(zip, password: password, into: destination, options: options)
        case let .appleEncryptedArchive(archive):
            try await Self.apple { () async throws(AEAError) in try await archive.extract(into: destination, options: Self.aeaOptions(options)) }
        case let .appleArchive(archive):
            try await Self.apple { () async throws(AEAError) in try await archive.extract(into: destination, options: Self.aeaOptions(options)) }
        case let .xip(archive):
            try await Self.apple { () async throws(AEAError) in try await archive.extract(into: destination, options: Self.aeaOptions(options)) }
        case let .compressedFile(file):
            try await Self.apple { () async throws(AEAError) in
                try await file.extract(into: destination, name: Self.decompressedName(for: path), options: Self.aeaOptions(options))
            }
        case let .stream(archive):
            try await Self.apple { () async throws(AEAError) in try await archive.extract(into: destination, options: Self.aeaOptions(options)) }
        case let .macEncoded(file):
            try await Self.extractMacEncoded(file, into: destination, options: options)
        case let .sevenZip(archive, password):
            try await Self.extractSevenZip(archive, password: password, into: destination, options: options)
        case let .rar(archive):
            try await Self.extractRar(archive, into: destination, options: options)
        }
    }

    /// A 7z's extraction, Disk's report as the summary. A password failure mid-way (traditional 7z can't tell a wrong
    /// password from damage before decoding) asks for the password again.
    private static func extractSevenZip(
        _ archive: SevenZipArchive, password: String?, into destination: Destination, options: ArchiveOptions
    ) async throws(ArchiveError) -> ArchiveSummary {
        var sevenZipOptions = SevenZipExtractionOptions()
        sevenZipOptions.existingItems = options.existingItems
        sevenZipOptions.password = password
        sevenZipOptions.progress = options.disk.progress
        sevenZipOptions.keepsSpecialBits = options.keepsSpecialBits
        sevenZipOptions.maxConcurrency = options.disk.writers == DiskDefaults.writers ? nil : options.disk.writers
        sevenZipOptions.duplicates = options.disk.duplicates
        let result: SevenZipSummary
        do throws(SevenZipError) {
            result = try await archive.extract(into: destination, options: sevenZipOptions)
        } catch {
            if error.isPasswordFailure, password != nil { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            throw .sevenZip(error)
        }
        let report = result.report
        var summary = ArchiveSummary()
        summary.files = report.files
        summary.directories = report.directories
        summary.symbolicLinks = report.symbolicLinks
        summary.hardLinks = report.hardLinks
        summary.fileBytes = report.fileBytes
        summary.entries = report.files + report.directories + report.symbolicLinks + report.hardLinks + report.specialFiles
        summary.shortfalls = report.shortfalls
        summary.seconds = report.seconds
        summary.failures = result.failures.map { ArchiveFailure(path: $0.path.string, error: .sevenZip($0.error)) }
        summary.duplicatesDropped = report.duplicatesDropped
        summary.topLevelNames = report.topLevelNames
        return summary
    }

    /// A RAR's extraction, Disk's report as the summary: Unix modes applied as unrar applies them (less the umask,
    /// special bits as asked), older versions of files and links leaving the destination skipped.
    private static func extractRar(_ archive: RarArchive, into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var rarOptions = RarExtractionOptions()
        rarOptions.existingItems = options.existingItems
        rarOptions.duplicates = options.disk.duplicates
        rarOptions.progress = options.disk.progress
        rarOptions.appliesUnixModes = true
        rarOptions.keepsSpecialBits = options.keepsSpecialBits
        rarOptions.maxConcurrency = options.disk.writers == DiskDefaults.writers ? nil : options.disk.writers
        let result: RarSummary
        do throws(RarError) {
            result = try await archive.extract(into: destination, options: rarOptions)
        } catch {
            throw .rar(error)
        }
        let report = result.report
        var summary = ArchiveSummary()
        summary.files = report.files
        summary.directories = report.directories
        summary.symbolicLinks = report.symbolicLinks
        summary.hardLinks = report.hardLinks
        summary.fileBytes = report.fileBytes
        summary.entries = report.files + report.directories + report.symbolicLinks + report.hardLinks + report.specialFiles
        summary.shortfalls = report.shortfalls
        summary.seconds = report.seconds
        summary.failures = result.failures.map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) }
        summary.duplicatesDropped = report.duplicatesDropped
        summary.topLevelNames = report.topLevelNames
        return summary
    }

    /// A Mac encoding's extraction, its report as the summary.
    private static func extractMacEncoded(_ file: MacEncodedFile, into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var macOptions = MacEncodingOptions()
        macOptions.disk = options.disk
        macOptions.existingItems = options.existingItems
        macOptions.archiveUtility = options.archiveUtility
        let result: MacEncodingSummary
        do throws(MacEncodingError) {
            result = try await file.extract(into: destination, options: macOptions)
        } catch {
            throw .macEncoding(error)
        }
        var summary = ArchiveSummary()
        summary.files = result.report.files
        summary.entries = result.report.files
        summary.fileBytes = result.dataForkBytes
        summary.shortfalls = result.report.shortfalls
        summary.duplicatesDropped = result.report.duplicatesDropped
        summary.topLevelNames = result.report.topLevelNames
        summary.seconds = result.report.seconds
        return summary
    }

    /// Extracts everything into the directory `path` (made if needed), with `quarantine` on everything extracted
    /// (`nil`: none).
    @concurrent
    package func extract(to path: FilePath, quarantine: Quarantine? = nil, options: ArchiveOptions = .init()) async throws(ArchiveError) -> ArchiveSummary {
        var destinationOptions = DestinationOptions()
        destinationOptions.quarantine = quarantine
        let destination: Destination
        do throws(DiskError) {
            destination = try Destination(path, options: destinationOptions)
        } catch {
            throw .disk(error)
        }
        defer { destination.close() }
        return try await extract(into: destination, options: options)
    }

    /// NativeAEA's options from the archive options.
    static func aeaOptions(_ options: ArchiveOptions) -> AEAExtractionOptions {
        var aea = AEAExtractionOptions()
        aea.read = options.read
        aea.disk = options.disk
        aea.diskCompression = options.diskCompression
        aea.overwrite = options.existingItems == .replace
        aea.restoresOwnership = options.restoresOwnership
        aea.restoresDestinationMetadata = options.archiveUtility
        aea.restoresXIPDirectoryTimes = options.archiveUtility
        return aea
    }

    /// An Apple format's extraction, its statistics as the summary.
    private static func apple(_ body: () async throws(AEAError) -> AEAStatistics) async throws(ArchiveError) -> ArchiveSummary {
        let statistics: AEAStatistics
        do throws(AEAError) {
            statistics = try await body()
        } catch {
            throw .appleArchive(error)
        }
        var summary = ArchiveSummary()
        summary.entries = statistics.entries
        summary.files = statistics.files
        summary.directories = statistics.directories
        summary.symbolicLinks = statistics.symbolicLinks
        summary.hardLinks = statistics.hardLinks
        summary.fileBytes = statistics.fileBytes
        summary.shortfalls = statistics.shortfalls
        summary.duplicatesDropped = statistics.duplicatesDropped
        summary.topLevelNames = statistics.topLevelNames
        summary.failures = statistics.failures.map { failure in
            switch failure.error {
            case let .disk(error): ArchiveFailure(path: failure.path, error: .disk(error))
            }
        }
        summary.seconds = statistics.seconds
        return summary
    }

    private static func extractZip(_ zip: ZipArchive, password: String?, into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var zipOptions = options.zip
        zipOptions.password = password
        zipOptions.progress = options.disk.progress
        zipOptions.maxConcurrency = options.disk.writers == DiskDefaults.writers ? nil : options.disk.writers
        zipOptions.duplicates = options.disk.duplicates
        zipOptions.restoresOwnership = options.restoresOwnership
        zipOptions.keepsSpecialBits = options.keepsSpecialBits
        if options.archiveUtility {
            zipOptions.restoresLinkTimestamps = true
            zipOptions.decomposesNames = true
        }
        zipOptions.overwrite = switch options.existingItems {
        case .replace: .always
        case .skip, .fail: .never
        }
        // ZIP has no failing policy: under `.fail`, a kept item is the entry's failure.
        var kept: [String] = []
        let observer = ZipExtractionObserver(onEvent: { event in
            if case let .skipped(_, path) = event { kept.append(path.string) }
        })
        let result: ZipExtractionSummary
        do throws(ZipError) {
            result = try await zip.extract(into: destination, options: zipOptions, observer: observer)
        } catch {
            if password != nil, case .incorrectPassword = error { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            if let password, Self.mayBeWrongPassword(error, password, in: zip) { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            throw .zip(error)
        }
        if options.existingItems == .fail, let first = kept.first {
            throw .disk(.exists(first))
        }
        var summary = ArchiveSummary()
        let report = result.report
        summary.files = report.files
        summary.directories = report.directories
        summary.symbolicLinks = report.symbolicLinks
        summary.hardLinks = report.hardLinks
        summary.fileBytes = report.fileBytes
        summary.entries = report.files + report.directories + report.symbolicLinks + report.hardLinks + report.specialFiles
        summary.shortfalls = report.shortfalls
        summary.seconds = report.seconds
        summary.failures = result.failures.map { ArchiveFailure(path: $0.path.string, error: .zip($0.error)) }
        summary.duplicatesDropped = report.duplicatesDropped
        summary.topLevelNames = report.topLevelNames
        return summary
    }

    /// Whether `error` may be a wrong password rather than damage: traditional encryption checks a password against one
    /// byte, so 1 wrong password in 256 passes and decrypts garbage, which then fails its decoding or its CRC ("may
    /// instead be incorrect password", as Info-ZIP says). Only when the failing entry is traditionally encrypted and at
    /// most one file's check byte vouches for `password`: two or more passing (1 in 65,536 for a wrong one) make it
    /// damage, reported as such. (AES's verification value and MAC tell a wrong password apart themselves.)
    static func mayBeWrongPassword(_ error: ZipError, _ password: String, in zip: ZipArchive) -> Bool {
        let name: String
        switch error {
        case let .crcMismatch(entry, _, _), let .decoding(_, entry): name = entry
        default: return false
        }
        guard zip.entries.contains(where: { $0.path == name && $0.encryption == .traditional }) else { return false }
        var vouching = 0
        for entry in zip.entries where entry.encryption == .traditional && entry.kind == .file {
            if zip.passwordMatches(password, for: entry) { vouching += 1 }
            if vouching > 1 { return false }
        }
        return true
    }

    // MARK: Listing and verifying

    /// Calls `body` with each entry, in archive order.
    @concurrent
    package func list(options: ArchiveOptions = .init(), _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        switch reader {
        case let .zip(zip, _):
            for entry in zip.entries {
                let kind: ArchiveEntry.Kind = switch entry.kind {
                case .file: .file
                case .directory: .directory
                case .symlink: .symbolicLink
                }
                body(ArchiveEntry(
                    path: entry.path, kind: kind, size: Int(clamping: entry.uncompressedSize), linkTarget: nil, modificationTime: entry.modificationDate
                ))
            }
        case let .appleEncryptedArchive(archive):
            try await Self.listApple(body) { (each: @escaping (AAEntry) -> Void) async throws(AEAError) in try await archive.forEachEntry(options: options.read, each) }
        case let .appleArchive(archive):
            try await Self.listApple(body) { (each: @escaping (AAEntry) -> Void) async throws(AEAError) in try await archive.forEachEntry(options: options.read, each) }
        case let .xip(archive):
            try await Self.listApple(body) { (each: @escaping (AAEntry) -> Void) async throws(AEAError) in try await archive.forEachEntry(options: options.read, each) }
        case .compressedFile:
            // One file, its size unknown without decoding (gzip's trailer has it modulo 2^32 for one member only).
            body(ArchiveEntry(path: Self.decompressedName(for: path), kind: .file, size: 0, linkTarget: nil, modificationTime: nil))
        case let .stream(archive):
            try await Self.listApple(body) { (each: @escaping (AAEntry) -> Void) async throws(AEAError) in try await archive.forEachEntry(options: options.read, each) }
        case let .macEncoded(file):
            for item in file.files {
                body(ArchiveEntry(path: item.name, kind: .file, size: item.dataForkSize ?? 0, linkTarget: nil, modificationTime: nil))
            }
        case let .sevenZip(archive, _):
            for entry in archive.entries where !entry.isAnti {
                let kind: ArchiveEntry.Kind = switch entry.kind {
                case .file: .file
                case .directory: .directory
                case .symbolicLink: .symbolicLink
                }
                let time = entry.modificationTime.map { Date(timeIntervalSince1970: Double($0.seconds) + Double($0.nanoseconds) / 1e9) }
                body(ArchiveEntry(path: entry.path, kind: kind, size: Int(clamping: entry.size), linkTarget: nil, modificationTime: time))
            }
        case let .rar(archive):
            for entry in archive.entries {
                let kind: ArchiveEntry.Kind = switch entry.kind {
                // A copy of an earlier file is a file of its own once extracted.
                case .file, .fileCopy: .file
                case .directory: .directory
                case .symbolicLink: .symbolicLink
                case .hardLink: .hardLink
                }
                let time = entry.modificationTime.map { Date(timeIntervalSince1970: Double($0.seconds) + Double($0.nanoseconds) / 1e9) }
                body(ArchiveEntry(
                    path: entry.path, kind: kind, size: Int(clamping: entry.size ?? 0), linkTarget: entry.linkTarget, modificationTime: time
                ))
            }
        }
    }

    private static func listApple(
        _ body: @escaping (ArchiveEntry) -> Void, _ walk: (@escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics
    ) async throws(ArchiveError) {
        do throws(AEAError) {
            _ = try await walk { entry in
                let kind: ArchiveEntry.Kind = switch entry.header.type {
                // (A cluster's names: Apple Archive's and cpio's; a link to an earlier path: tar's.)
                case .regularFile?: entry.header.hardLinkCluster == nil && entry.header.hardLinkTarget == nil ? .file : .hardLink
                case .directory?: .directory
                case .symbolicLink?: .symbolicLink
                default: .other
                }
                let time = entry.header.modificationTime.map { Date(timeIntervalSince1970: Double($0.seconds) + Double($0.nanoseconds) / 1e9) }
                body(ArchiveEntry(path: entry.path, kind: kind, size: entry.size, linkTarget: entry.linkTarget, modificationTime: time))
            }
        } catch {
            throw .appleArchive(error)
        }
    }

    /// Reads everything and checks it (CRCs, MACs, checksums), writing nothing.
    ///
    /// - Returns: The entries that failed (a ZIP's are each reported; the Apple formats stop at the first, thrown).
    @concurrent
    package func verify(options: ArchiveOptions = .init()) async throws(ArchiveError) -> [ArchiveFailure] {
        switch reader {
        case let .zip(zip, password):
            // Every entry checked; each failure reported, none thrown.
            return await zip.verify(password: password).map { ArchiveFailure(path: $0.entry.path, error: .zip($0.error)) }
        case let .appleEncryptedArchive(archive):
            _ = try await Self.apple { () async throws(AEAError) in try await archive.verify(options: options.read) }
        case let .appleArchive(archive):
            _ = try await Self.apple { () async throws(AEAError) in try await archive.verify(options: options.read) }
        case let .xip(archive):
            _ = try await Self.apple { () async throws(AEAError) in try await archive.verify(options: options.read) }
        case let .compressedFile(file):
            do throws(AEAError) {
                _ = try await file.verify(options: options.read)
            } catch {
                throw .appleArchive(error)
            }
        case let .stream(archive):
            _ = try await Self.apple { () async throws(AEAError) in try await archive.verify(options: options.read) }
        case let .macEncoded(file):
            do throws(MacEncodingError) {
                _ = try await file.verify()
            } catch {
                throw .macEncoding(error)
            }
        case let .sevenZip(archive, password):
            // Every entry checked; each failure reported, none thrown.
            return await archive.verify(password: password).map { ArchiveFailure(path: $0.path.string, error: .sevenZip($0.error)) }
        case let .rar(archive):
            // Every file checked; each failure reported, cancellation thrown.
            do throws(RarError) {
                return try await archive.verify().map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) }
            } catch {
                throw .rar(error)
            }
        }
        return []
    }
}
