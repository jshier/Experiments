import Bytes
public import Disk
import Foundation
public import Native7z
public import NativeAEA
import NativeMacEncodings
public import NativeRar
public import NativeStuffIt
public import NativeZip

/// How an archive is extracted: the same choices for every format, with ZIP's own in ``zip`` and the Apple formats'
/// reading in ``read``.
public struct ArchiveOptions: Sendable {
    public init() {}

    /// Disk's, for every format (each format's own Disk settings, ``zip``'s included, are replaced by these): writers,
    /// file system width (each format uses at most `writers`), progress, timings, stopping at the first failure, and
    /// what happens to an entry whose name the archive already used.
    ///
    /// - `stopsOnFirstFailure`: on by default, so the first entry that fails stops the extraction and is thrown (files
    ///   extracted before it stay); off, failures are recorded in ``ArchiveSummary/failures`` and the rest is
    ///   extracted. (A password that fails mid-way is then one of those failures, not a ``ArchiveError/credential(_:)``
    ///   to ask again for: ZIP and 7z ask again only for a thrown failure.)
    /// - `duplicates`: `.fail` by default, as ``existingItems`` (Archive Utility's expansion keeps the first, `-d
    ///   --overwrite` the last).
    public var disk = Self.defaultDisk
    /// Only these entries, with what they need (`extract -- SELECTORS`): matched as `list` shows names (a folder brings
    /// what's beneath it), never through links; a hard link's data entry is written under a hidden name and linked
    /// from there; folders above a selected entry are made with default metadata. Selectors that matched nothing are in
    /// ``ArchiveSummary/unmatched``. `nil` (the default): everything.
    ///
    /// A selector names a path's first entry, under every `disk.duplicates` policy (which governs whole extractions).
    /// `.aar`, `.aea`, and `.xip` stop reading once exact selectors have each found their entry (no glob, no folder, no
    /// match beneath a selector): such an extraction of an archive damaged past what it selected succeeds where a whole
    /// one fails, as `cat` does (every byte extracted was checked), and ``ArchiveSummary/duplicatesDropped`` counts only
    /// what was read. A `.xip`'s content SHA-1 is skipped unless ``authenticatesContent``. And a later entry beneath a
    /// selected file isn't reached: an `.aar` entry `X/..namedfork/rsrc` (a resource fork written by name, odd or
    /// hostile) after the selected file `X` is selected by a whole read, not by one that stopped at `X`.
    public var selection: EntrySelection?
    /// With a ``selection``: still check a `.xip`'s content SHA-1 (the whole stored content read beside the walk; each
    /// pbzx block's own check vouches for the bytes extracted either way). Whole extractions check it with `read`'s
    /// `verifyChecksums`.
    public var authenticatesContent = false
    /// What happens to an item already where an entry goes: fail (the default, as `aa extract`), replace, or skip.
    /// (ZIP has no failing policy of its own: under `.fail` the entry is skipped, the rest extracted, and then the first
    /// such item is thrown, or each is a failure with `disk.stopsOnFirstFailure` off.)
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
    /// The most streams, folders, or entries decoded at once by the formats that decode several in parallel, verifying
    /// and extracting: RAR's streams and 7z's folders (their `maxDecoders`), ZIP's entries (verifying). `nil`, the
    /// default, keeps each format's own (RAR and 7z: a decoder per writer; ZIP: one per active core). The Apple
    /// formats' segments take ``read``'s `decodeThreads` instead.
    public var decoders: Int?
    /// ZIP's own choices (junking paths, lowercasing, freshen and update, timestamps). Its password, Disk settings
    /// (``disk``), overwrite policy, ownership and special bits, and (with ``archiveUtility``) link times and decomposed
    /// names come from the archive and the options above.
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
    /// How long it waited for other extractions to make room before anything was made (``Archive/extract(to:quarantine:options:admission:)``
    /// with an admission): zero otherwise.
    public var waited: Duration = .zero
    public var files = 0
    public var directories = 0
    public var symbolicLinks = 0
    /// Names made as hard links (and copies, on volumes without them: ``shortfalls``).
    public var hardLinks = 0
    /// Bytes of file contents (before any compression on disk).
    public var fileBytes = 0
    /// What the volume couldn't hold (Disk's `VolumeShortfalls`).
    public var shortfalls = VolumeShortfalls()
    /// Entries that failed without stopping the extraction, in order: only with ``ArchiveOptions/disk``'s
    /// `stopsOnFirstFailure` off (on, the default, the first failure is thrown instead), for every format.
    public var failures: [ArchiveFailure] = []
    /// Entries dropped because an earlier one had their name (`duplicates` `.keepFirst`: Archive Utility's rule).
    public var duplicatesDropped = 0
    /// The archive's top-level names, as Archive Utility counts them to choose one item or a folder; `nil` where the
    /// format doesn't say (the folder is then decided from what's on disk).
    public var topLevelNames: TopLevelNames?
    /// With ``ArchiveOptions/selection``: the selectors that matched no entry, each with where its path leads through
    /// the archive's links (extraction matches stored names: `extract -- link/file` names nothing, and says the entry
    /// is stored as `real/file`).
    public var unmatched: [UnmatchedSelector] = []
    public var seconds = 0.0
    /// Disk's time per phase (Disk times every phase, whatever `collectsTimings` says).
    package var phaseSeconds: [ExtractionPhase: Double] = [:]

    public init() {}

    /// Disk's report of an extraction as the summary, with the format's `failures`.
    package init(report: ExtractionReport<some Error>, failures: [ArchiveFailure]) {
        files = report.files
        directories = report.directories
        symbolicLinks = report.symbolicLinks
        hardLinks = report.hardLinks
        fileBytes = report.fileBytes
        entries = report.files + report.directories + report.symbolicLinks + report.hardLinks + report.specialFiles
        shortfalls = report.shortfalls
        self.failures = failures
        duplicatesDropped = report.duplicatesDropped
        topLevelNames = report.topLevelNames
        seconds = report.seconds
        phaseSeconds = report.phaseSeconds
    }
}

/// An entry that failed, and why.
public struct ArchiveFailure: Sendable, CustomStringConvertible {
    /// Its path, relative to the destination.
    public var path: String
    public var error: ArchiveError

    public var description: String { "\(path): \(error)" }
}

/// An archive opened and ready to extract, list, or verify, whatever its format: its directory or prologue read, its
/// keys accepted. Close it when done with it (the Apple formats keep their file open).
///
/// ```swift
/// let archive = try Archive.open(path, credentials: credentials)     // .credential(request) if it needs one
/// defer { archive.close() }
/// let summary = try await archive.extract(into: destination, options: options)
/// ```
///
/// Each format's extraction, listing, and verification is behind ``ArchiveReading`` (``reading``); ``Reader`` is kept
/// for what only one format does.
public struct Archive: Sendable {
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
        /// StuffIt: the classic, StuffIt 5, and StuffIt X containers, and Windows self-extractors.
        case stuffIt(StuffItArchive, password: String?)
        /// A plain XAR archive (not a `.xip`, a `.pkg`, or a `.mpkg`).
        case xar(XARArchive)
    }

    public let path: FilePath
    package let reader: Reader

    /// An archive from a reader the caller opened (a tool with keys `open(_:credentials:)` doesn't take: a
    /// key from a server, a signer's key from a file).
    package init(path: FilePath, reader: Reader) {
        self.path = path
        self.reader = reader
        id = archiveIDs.add(1, ordering: .relaxed).newValue
    }

    /// Names this opening of the archive, so a catalog it made can be told from another archive's (and copies of the
    /// archive share it).
    package let id: UInt64

    /// The reader behind the format-independent operations: the one switch over ``Reader``.
    package var reading: any ArchiveReading {
        switch reader {
        case let .zip(zip, password): ZipReading(zip: zip, password: password)
        case let .appleEncryptedArchive(archive): AppleReading(archive: archive, format: .appleEncryptedArchive)
        case let .appleArchive(archive): AppleReading(archive: archive, format: .appleArchive)
        case let .xip(archive): AppleReading(archive: archive, format: .xip)
        case let .compressedFile(file): CompressedFileReading(file: file, name: Self.decompressedName(for: path))
        case let .stream(archive): AppleReading(archive: archive, format: archive.kind == .tar ? .tar : .cpio)
        case let .macEncoded(file): MacEncodedReading(file: file)
        case let .sevenZip(archive, password): SevenZipReading(archive: archive, password: password)
        case let .rar(archive): RarReading(archive: archive)
        case let .stuffIt(archive, password): StuffItReading(archive: archive, password: password)
        case let .xar(archive): XARReading(archive: archive)
        }
    }

    public var format: ArchiveFormat { reading.format }

    /// How many entries the archive holds, where opening it read them (ZIP, 7z, RAR, a single compressed or encoded
    /// file), else `nil` (the Apple formats, tar, cpio, StuffIt: known only once read).
    public var knownEntryCount: Int? { reading.knownEntryCount }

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
        return ArchiveFormat.compressedTarExtensions.contains(ext) ? name.stem + ".tar" : name.stem
    }

    /// Opens `path` with what the user has entered: before anything is extracted, an archive that needs a password or
    /// key (or got a wrong one) throws ``ArchiveError/credential(_:)``.
    ///
    /// - ZIP: a password if any entry is encrypted, checked against the first one (its check bytes, or AES's
    ///   verification value).
    /// - 7z: an encrypted header needs the password to open (a wrong one fails its decoding or CRC); encrypted data
    ///   alone opens, and needs the password, checked against the first encrypted folder.
    /// - RAR: encryption (of headers or data) can't be decrypted yet, so it's ``ArchiveError/unsupported(_:)``, never
    ///   a password to ask for; so are RAR 1.4, RAR 1.5–4.x, and formats newer than RAR5.
    /// - `.aea`: profile 0 (signed, Xcode's) needs nothing, or the signer's public key when there's no certificate
    ///   chain; profiles 1 and 2 the symmetric key; profiles 3 and 4 the recipient's private key; profile 5 the
    ///   password. A wrong key, or text that isn't one, is asked for again; on profiles 2 and 4 a wrong signer's key
    ///   reads as a wrong key (the main key derives from both).
    /// - `.xip`: its signature checked against its certificate chain.
    public static func open(_ path: FilePath, credentials: ArchiveCredentials = .init()) throws(ArchiveError) -> Archive {
        guard let format = try ArchiveFormat(detecting: path) else {
            throw .unrecognizedFormat(path.lastComponent?.string ?? path.string)
        }
        let reader: Reader
        switch format {
        case .zip: reader = try ZipReading.open(path, credentials: credentials)
        case .appleEncryptedArchive: reader = try .appleEncryptedArchive(openEncryptedArchive(path, credentials: credentials))
        case .appleArchive:
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Reader.appleArchive(AppleArchiveFile(path: path))
            }
        case .xip:
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in try Reader.xip(XIPArchive(path: path)) }
        case .compressedFile:
            // A compressed tar or cpio (by its first decoded bytes) is extracted as the archive it holds.
            if let archive = try? StreamArchive(path: path) { return Archive(path: path, reader: .stream(archive)) }
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Reader.compressedFile(CompressedFile(path: path))
            }
        case .tar, .cpio:
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Reader.stream(StreamArchive(path: path))
            }
        case .macEncoded:
            let file = try rethrowing(as: { ArchiveError.macEncoding($0) }) { () throws(MacEncodingError) in
                try MacEncodedFile(path: path)
            }
            // A StuffIt archive inside is read through; anything else (or one this can't read) is the wrapped file.
            reader = try StuffItReading.openWrapped(in: file, path: path, credentials: credentials) ?? .macEncoded(file)
        case .sevenZip: reader = try SevenZipReading.open(path, credentials: credentials)
        case .rar: reader = try RarReading.open(path, credentials: credentials)
        case .stuffIt: reader = try StuffItReading.open(path, credentials: credentials)
        case .xar: reader = try XARReading.open(path)
        }
        return Archive(path: path, reader: reader)
    }

    /// Closes the archive's file once it's read: the Apple formats keep a descriptor open from opening to here (a ZIP
    /// is a mapping, released with the last copy of its reader). Safe to call more than once.
    public func close() {
        reading.close()
    }

    // MARK: Extracting, listing, verifying

    /// Extracts everything into `destination` (a directory the caller opened: a staging directory an app publishes),
    /// with the format's policies on a duplicate of its descriptor. Everything extracted gets the destination's
    /// quarantine.
    @concurrent
    package func extract(into destination: Destination, options: ArchiveOptions = .init()) async throws(ArchiveError) -> ArchiveSummary {
        guard let selection = options.selection else { return try await reading.extract(into: destination, options: options) }
        switch format {
        case .zip, .sevenZip, .rar, .stuffIt, .xar, .appleEncryptedArchive, .appleArchive, .xip, .tar, .cpio:
            return try await reading.extract(into: destination, options: options)
        case .compressedFile, .macEncoded:
            // One item (a Mac encoding's resource fork goes with its file): all of it, or nothing.
            let choice = try await reading.catalog(options: ContentOptions()).extractionChoice(selection)
            var everything = options
            everything.selection = nil
            var summary = choice.selected.isEmpty ? ArchiveSummary() : try await reading.extract(into: destination, options: everything)
            summary.unmatched = choice.unmatched
            return summary
        }
    }

    /// Extracts everything into the directory `path` (made if needed), with `quarantine` on everything extracted
    /// (`nil`: none). With `admission`, it waits first while other extractions take what the machine and the volume have
    /// (``ExpansionAdmission/whileAdmitted(_:into:options:progress:_:)``, as Unwrap's expansions wait), counting into
    /// `options.disk.progress` (one made if none is given).
    @concurrent
    package func extract(
        to path: FilePath, quarantine: Quarantine? = nil, options: ArchiveOptions = .init(), admission: ExpansionAdmission? = nil
    ) async throws(ArchiveError) -> ArchiveSummary {
        guard let admission else { return try await extractNow(to: path, quarantine: quarantine, options: options) }
        var options = options
        let progress = options.disk.progress ?? ExtractionProgress()
        options.disk.progress = progress
        // The volume it goes to: the directory, or the nearest folder above it that exists (it's made when extracting).
        var volumeDirectory = path.isEmpty ? FilePath(".") : path
        while !FileManager.default.fileExists(atPath: volumeDirectory.string), !volumeDirectory.removingLastComponent().isEmpty {
            volumeDirectory = volumeDirectory.removingLastComponent()
        }
        if !FileManager.default.fileExists(atPath: volumeDirectory.string) { volumeDirectory = "." }
        return try await admission.whileAdmitted(self, into: volumeDirectory, options: options, progress: progress) { waited async throws(ArchiveError) in
            var summary = try await extractNow(to: path, quarantine: quarantine, options: options)
            summary.waited = waited
            return summary
        }
    }

    private func extractNow(to path: FilePath, quarantine: Quarantine?, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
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

    /// Reads everything and checks it (CRCs, MACs, checksums), writing nothing.
    ///
    /// - Returns: The entries that failed: ZIP, 7z, and RAR check every entry and report each failure; the Apple
    ///   formats and the Mac encodings stop at the first, thrown.
    /// - Throws: A cancellation (``ArchiveError/isCancellation``) if the task is cancelled before everything was
    ///   checked, whatever the format: the entries left unchecked are never reported as intact.
    @concurrent
    package func verify(options: ArchiveOptions = .init()) async throws(ArchiveError) -> [ArchiveFailure] {
        try await reading.verify(options: options)
    }
}
