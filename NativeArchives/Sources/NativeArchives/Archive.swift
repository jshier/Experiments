import Bytes
public import BytesAsync
public import Disk
import FileBytes
public import Native7z
public import NativeAEA
public import NativeCab
public import NativeLha
import NativeMacEncodings
public import NativeRar
public import NativeStuffIt
public import NativeTNEF
public import NativeZip

/// How an archive is extracted: the same choices for every format, with ZIP's own in ``zip`` and the Apple formats'
/// reading in ``read``.
public struct ArchiveOptions: Sendable {
    /// Options for a machine with `resources`, by default this one: ``disk``'s widths come from it here, and each format
    /// asks it for the decoders and memory it can use when it runs. A setting given (``decoders``, ``read``'s, ``disk``'s)
    /// wins over it.
    public init(resources: SystemResources = .current) {
        self.resources = resources
        disk = Self.defaultDisk(resources)
        read = AEAReadOptions(resources: resources)
    }

    /// The machine the options were made for. Its `storage`, when `nil`, is filled in as an extraction starts with what
    /// the process's earlier ones found of the destination's volume (Disk's `VolumeSlots.storage`).
    public internal(set) var resources: SystemResources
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
    public var disk: ExtractionSettings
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
    /// The archive's own problems (``Archive/problems``) are the caller's to report: an extraction neither throws them nor
    /// records them among its failures, so a thrown error is an entry's (or the archive's reading's). The expansion's.
    package var leavesProblems = false
    /// For the reader of one part of an archive made of several: set by ``CompositeReading``.
    var part: ArchivePart?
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
    public var read: AEAReadOptions
    /// The most streams, folders, or entries decoded at once by the formats that decode several in parallel, verifying
    /// and extracting: RAR's streams and 7z's folders (their `maxDecoders`), and verifying, ZIP's, LHA's and XAR's files and
    /// StuffIt's forks (``verificationWorkers``). `nil`, the default, has each format choose from ``resources`` (every core;
    /// RAR and 7z fewer writing to a slow disk). The
    /// Apple formats' segments, and compressed streams, take ``read``'s `decodeThreads` instead.
    public var decoders: Int?
    /// ZIP's own choices (junking paths, lowercasing, freshen and update, timestamps). Its password, Disk settings
    /// (``disk``), overwrite policy, ownership and special bits, and (with ``archiveUtility``) link times and decomposed
    /// names come from the archive and the options above.
    public var zip = ZipExtractionOptions()

    /// The files the formats that check them one by one (`checkEach`: ZIP, LHA, StuffIt, XAR) decode at once: ``decoders``
    /// when set, else every core.
    package var verificationWorkers: Int { decoders ?? resources.cores }

    /// Reading the archive's catalog as these read it.
    var contentOptions: ContentOptions {
        var content = ContentOptions(resources: resources)
        content.decoders = decoders
        return content
    }

    /// Disk's defaults, with an archive's own duplicates failing as items already there do.
    private static func defaultDisk(_ resources: SystemResources) -> ExtractionSettings {
        var settings = ExtractionSettings(resources: resources)
        settings.duplicates = .fail
        return settings
    }

    /// These, knowing the speed of the volume written to, if the caller didn't say and the process does (`storage`).
    package func writing(at storage: SystemResources.Storage?) -> ArchiveOptions {
        guard resources.storage == nil, let storage else { return self }
        var options = self
        options.resources.storage = storage
        if options.read.resources.storage == nil { options.read.resources.storage = storage }
        return options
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
    /// What's wrong with the archive itself (``Archive/problems``) though every entry it lists came out: only an expansion
    /// (``ArchiveExpansion``) says this, and publishes what it made. Extracting throws these or lists them in ``failures``.
    public var problems: [ArchiveFailure] = []
    /// Whether some of those are about a part of the archive that was left out (``CompositeReading``).
    var leavesPartsOut = false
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

    /// A format's summary, its errors wrapped by `wrap`.
    init<Entry, Failure>(_ summary: ExtractionSummary<EntryExtractionFailure<Entry, Failure>, Failure>, _ wrap: (Failure) -> ArchiveError) {
        self.init(report: summary.report, failures: summary.failures.map { ArchiveFailure(path: $0.path.string, error: wrap($0.error)) })
    }
}

/// An entry that failed, and why.
public struct ArchiveFailure: Sendable, CustomStringConvertible {
    /// Its path, relative to the destination.
    public var path: String
    public var error: ArchiveError

    public var description: String { path.isEmpty ? "\(error)" : "\(path): \(error)" }

    /// The error's message, after the path of what it's about if that's within the archive.
    public var message: String { path.isEmpty ? error.message : "\(path): \(error.message)" }
}

/// An archive opened and ready to extract, list, or verify, whatever its format: its directory or prologue read, its
/// keys accepted. Close it when done with it (the Apple formats keep their file open).
///
/// ```swift
/// let archive = try await Archive.open(at: path, credentials: credentials)     // .credential(request) if it needs one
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
        /// 7z, opened with the password it needs (if it's encrypted), which it keeps.
        case sevenZip(SevenZipArchive)
        /// RAR (RAR5), any volume of a set opened as the set.
        case rar(RarArchive)
        /// StuffIt: the classic, StuffIt 5, and StuffIt X containers, and Windows self-extractors.
        case stuffIt(StuffItArchive, password: String?)
        /// LHA: `.lzh`, `.lha`, `.lzs`, and self-extractors.
        case lha(LhaArchive)
        /// A Microsoft cabinet, any of a set opened as the set, or the one in a Windows program.
        case cabinet(CabinetArchive)
        /// A TNEF message, `winmail.dat`.
        case tnef(TNEFArchive)
        /// A plain XAR archive (not a `.xip`, a `.pkg`, or a `.mpkg`).
        case xar(XARArchive)
        /// An installer package (`.pkg`, `.mpkg`): a XAR archive of payloads, each an archive of its own.
        case package(InstallerPackage, PartFailures)
        /// A Debian package. (RPM packages and `ar` archives are ``stream(_:)``s.)
        case debian(DebianPackage)
        /// A split file (`NAME.EXT.001`, …) holding none of the above: the file its parts make.
        case splitFile(SplitFile)
    }

    /// The file opened: of a set of volumes, the one given.
    public let path: FilePath
    package let reader: Reader
    /// The numbered parts the reader was given as one file; `nil` for one file, and for the formats that find their own.
    let parts: SplitParts?
    /// What's wrong with its files as a set.
    private let setProblems: [ArchiveFailure]
    /// The files a StuffIt split file was read from; `nil` for anything else.
    private let macParts: [FilePath]?

    /// An archive from a reader the caller opened (a tool with keys `open(_:credentials:)` doesn't take: a
    /// key from a server, a signer's key from a file).
    package init(path: FilePath, parts: SplitParts? = nil, macParts: [FilePath]? = nil, reader: Reader) {
        self.path = path
        self.parts = parts
        self.macParts = macParts
        self.reader = reader
        setProblems = Self.setProblems(reader, parts: parts)
        id = archiveIDs.add(1, ordering: .relaxed).newValue
    }

    /// The files it's read from: ``path``, or every volume of its set, in order.
    package var volumePaths: [FilePath] {
        switch reader {
        // (Of the parts given them, those the archive is in.)
        case let .zip(zip, _): zip.volumePaths
        case let .sevenZip(archive): archive.volumes
        case let .rar(archive): parts?.paths ?? archive.volumePaths
        default: parts?.paths ?? macParts ?? [path]
        }
    }

    /// Names this opening of the archive, so a catalog it made can be told from another archive's (and copies of the
    /// archive share it).
    package let id: UInt64

    /// The reader behind the format-independent operations: the one switch over ``Reader``, with what's wrong with a set
    /// of files reported by them all.
    package var reading: any ArchiveReading {
        parts == nil && setProblems.isEmpty ? formatReading : SetReading(base: formatReading, parts: parts, setProblems: setProblems)
    }

    private var formatReading: any ArchiveReading {
        switch reader {
        case let .zip(zip, password): ZipReading(zip: zip, password: password)
        case let .appleEncryptedArchive(archive): AppleReading(archive: archive, format: .appleEncryptedArchive)
        case let .appleArchive(archive): AppleReading(archive: archive, format: .appleArchive)
        case let .xip(archive): AppleReading(archive: archive, format: .xip)
        case let .compressedFile(file): CompressedFileReading(file: file, name: Self.decompressedName(for: path))
        case let .stream(archive): AppleReading(archive: archive, format: ArchiveFormat(of: archive))
        case let .debian(package): AppleReading(archive: package, format: .debianPackage)
        case let .macEncoded(file): MacEncodedReading(file: file)
        case let .sevenZip(archive): SevenZipReading(archive: archive)
        case let .rar(archive): RarReading(archive: archive)
        case let .stuffIt(archive, password): StuffItReading(archive: archive, password: password)
        case let .lha(archive): LhaReading(archive: archive)
        case let .cabinet(archive): CabReading(archive: archive)
        case let .tnef(archive): TNEFReading(archive: archive)
        case let .xar(archive): XARReading(archive: archive)
        case let .package(package, failures): Self.reading(package, failures)
        case let .splitFile(file): SplitFileReading(file: file)
        }
    }

    public var format: ArchiveFormat { reading.format }

    /// What's wrong with the archive itself, known once it's open: a set's missing or damaged files, an LHA header
    /// that can't be read and hides what follows it. Extracting and verifying report these too, after doing what they can;
    /// a client that lists or reads the archive says them, since what it can't show may be in them.
    public var problems: [ArchiveFailure] { reading.problems }

    /// How many entries the archive holds, where opening it read them (ZIP, 7z, RAR, LHA, cabinets, a single compressed
    /// or encoded file), else `nil` (the Apple formats, tar, cpio, StuffIt: known only once read).
    public var knownEntryCount: Int? { reading.knownEntryCount }

    /// What a single compressed file decodes to, as `gunzip` and Archive Utility name it: its name less its
    /// compression's extension (`notes.txt.gz` → `notes.txt`), a compressed tar's short forms becoming `.tar`
    /// (`site.tgz` → `site.tar`), and a name without a known extension given `.out` (`data` → `data.out`).
    package static func decompressedName(for path: FilePath) -> String {
        guard var name = path.lastComponent else { return "Decompressed" }
        // A split one's part (`notes.txt.gz.001`): named without its number, when what's left says what it is.
        if let part = NumberedParts(fileName: name.string), let whole = FilePath.Component(part.wholeName),
           let ext = whole.extension?.lowercased(), ArchiveFormat.compressedExtensions.contains(ext) { name = whole }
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
    ///
    /// Any volume of a set opens the set, and numbered parts (`NAME.EXT.001`, …) the file they make, whatever it is.
    ///
    /// Never on the caller's actor (`@concurrent`): opening reads the file and those beside it, and can derive a key or check
    /// a signature. The tools, whose main thread is theirs to wait on, use ``open(_:credentials:)``.
    @concurrent
    public static func open(at path: FilePath, credentials: ArchiveCredentials = .init()) async throws(ArchiveError) -> Archive {
        try open(path, credentials: credentials)
    }

    /// ``open(at:credentials:)`` on the calling thread, which waits for the disk: `package`, so no app calls it on its main one.
    package static func open(_ path: FilePath, credentials: ArchiveCredentials = .init()) throws(ArchiveError) -> Archive {
        try open(ArchiveSource(path), credentials: credentials)
    }

    /// ``open(_:credentials:)`` for a source already looked at.
    package static func open(_ source: ArchiveSource, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive {
        guard let parts = source.parts else { return try openReader(source, credentials: credentials) }
        do throws(ArchiveError) { return try openReader(source, credentials: credentials) } catch { throw parts.explanation(of: error) ?? error }
    }

    private static func openReader(_ source: ArchiveSource, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive {
        // What Apple's formats, tar, cpio, and compressed files are read from, and the name their extension is in.
        let path = source.path, whole = source.wholePath
        guard let format = source.format else {
            throw .unrecognizedFormat(path.lastComponent?.string ?? path.string)
        }
        let reader: Reader
        switch format {
        case .zip: reader = try ZipReading.open(path, volumes: source.parts, credentials: credentials)
        case .appleEncryptedArchive: reader = try .appleEncryptedArchive(openEncryptedArchive(source, credentials: credentials))
        case .appleArchive:
            let file = try source.openFile()
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Reader.appleArchive(AppleArchiveFile(file: file, path: whole))
            }
        case .xip:
            let file = try source.openFile()
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in try Reader.xip(XIPArchive(file: file, path: whole)) }
        case .compressedFile:
            if try isDiskImage(source) { throw .unsupported("“\(whole.lastComponent?.string ?? whole.string)”, a disk image,") }
            // A compressed tar or cpio (by its first decoded bytes) is extracted as the archive it holds.
            if let archive = try? StreamArchive(file: source.openFile(), path: whole) {
                return Archive(path: path, parts: source.parts, reader: .stream(archive))
            }
            let file = try source.openFile()
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Reader.compressedFile(CompressedFile(file: file, path: whole))
            }
        case .tar, .cpio:
            let file = try source.openFile()
            reader = try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Reader.stream(StreamArchive(file: file, path: whole))
            }
        case .splitFile:
            guard let parts = source.parts else { throw .unrecognizedFormat(path.lastComponent?.string ?? path.string) }
            reader = try .splitFile(SplitFile(parts))
        // The formats read from one mapping: a split one's parts are joined for them.
        case .rar where source.parts != nil, .stuffIt where source.parts != nil, .xar where source.parts != nil, .macEncoded where source.parts != nil,
             .lha where source.parts != nil, .cabinet where source.parts != nil, .tnef where source.parts != nil:
            reader = try openJoined(source, format: format, credentials: credentials)
        case let .macEncoded(encoding):
            let file: MacEncodedFile
            do throws(MacEncodingError) {
                file = try MacEncodedFile(path: path, format: encoding)
            } catch {
                throw StuffItReading.truncation(of: path, encoding, error) ?? .macEncoding(error)
            }
            // A StuffIt archive inside is read through; anything else (or one this can't read) is the wrapped file.
            let wrapped = try StuffItReading.openWrapped(in: file, path: path, credentials: credentials) ?? .macEncoded(file)
            return Archive(path: path, macParts: file.partPaths, reader: wrapped)
        case .sevenZip: reader = try SevenZipReading.open(path, volumes: source.parts, credentials: credentials)
        case .rar: reader = try RarReading.open(path, credentials: credentials)
        case .stuffIt: reader = try StuffItReading.open(path, credentials: credentials)
        case .lha: reader = try LhaReading.open(path)
        case .cabinet: reader = try CabReading.open(path)
        case .tnef: reader = try TNEFReading.open(path)
        case .xar: reader = try XARReading.open(path)
        case .installerPackage: reader = try openPackage(source)
        case .debianPackage:
            let file = try source.openFile()
            reader = try rethrowing(as: { ArchiveError(opening: $0) }) { () throws(AEAError) in try Reader.debian(DebianPackage(file: file, path: whole)) }
        case .rpm, .ar:
            let file = try source.openFile()
            reader = try rethrowing(as: { ArchiveError(opening: $0) }) { () throws(AEAError) in try Reader.stream(StreamArchive(file: file, path: whole)) }
        }
        return Archive(path: path, parts: source.parts, reader: reader)
    }

    /// Whether what starts like a compressed file is a disk image: its first block is one (LZFSE, xz, bzip2), and only the
    /// trailer, `koly` 512 bytes from its end, says so. Looked for only where the name isn't a compressed file's.
    private static func isDiskImage(_ source: ArchiveSource) throws(ArchiveError) -> Bool {
        if let ext = source.wholePath.extension?.lowercased(), ArchiveFormat.compressedExtensions.contains(ext) { return false }
        let file = try source.openFile()
        defer { file.close() }
        return try rethrowing(as: { ArchiveError(opening: source.path, $0) }) { () throws(DiskError) in
            guard file.count >= 512 else { return false }
            return try file.read(at: file.count - 512, count: 4).elementsEqual("koly".utf8)
        }
    }

    /// Opens a split archive of a format read from one mapping, its parts joined in a temporary file.
    private static func openJoined(_ source: ArchiveSource, format: ArchiveFormat, credentials: ArchiveCredentials) throws(ArchiveError) -> Reader {
        let file = try source.joined(source.parts!), path = source.wholePath
        switch format {
        case .rar: return try RarReading.open(path, file: file, credentials: credentials)
        case .stuffIt: return try StuffItReading.open(path, file: file, credentials: credentials)
        case .xar: return try XARReading.open(path, file: file)
        case .lha: return try LhaReading.open(path, file: file)
        // (Any other cabinets of its set are found beside it, by the name its parts make.)
        case .cabinet: return try CabReading.open(path, file: file)
        case .tnef: return try TNEFReading.open(path, file: file)
        default:
            let encoded = try rethrowing(as: { ArchiveError.macEncoding($0) }) { () throws(MacEncodingError) in try MacEncodedFile(file: file, path: path) }
            return try StuffItReading.openWrapped(in: encoded, path: path, credentials: credentials) ?? .macEncoded(encoded)
        }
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
        let options = options.writing(at: destination.storage)
        guard let selection = options.selection else { return try await reading.extract(into: destination, options: options) }
        switch format {
        case .zip, .sevenZip, .rar, .stuffIt, .xar, .installerPackage, .appleEncryptedArchive, .appleArchive, .xip, .tar, .cpio, .debianPackage, .rpm, .ar, .lha, .cabinet, .tnef:
            return try await reading.extract(into: destination, options: options)
        case .compressedFile, .macEncoded, .splitFile:
            // One item (a Mac encoding's resource fork goes with its file): all of it, or nothing.
            let choice = try await reading.catalog(options: options.contentOptions).extractionChoice(selection)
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
    public func extract(
        to path: FilePath, quarantine: Quarantine? = nil, options: ArchiveOptions = .init(), admission: ExpansionAdmission? = nil
    ) async throws(ArchiveError) -> ArchiveSummary {
        guard let admission else { return try await extractNow(to: path, quarantine: quarantine, options: options) }
        var options = options
        let progress = options.disk.progress ?? ExtractionProgress()
        options.disk.progress = progress
        // The volume it goes to: the directory, or the nearest folder above it that exists (it's made when extracting).
        var volumeDirectory = path.isEmpty ? FilePath(".") : path
        func exists(_ path: FilePath) -> Bool { FileIO.exists(Array(path.string.utf8)) }
        while !exists(volumeDirectory), !volumeDirectory.removingLastComponent().isEmpty {
            volumeDirectory = volumeDirectory.removingLastComponent()
        }
        if !exists(volumeDirectory) { volumeDirectory = "." }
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
    /// - Returns: The entries that failed: ZIP, 7z, RAR, StuffIt, LHA, cabinets, and XAR check every entry and report each
    ///   failure (and ``problems``); the Apple formats (but for a tar's sparse files whose maps are wrong)
    ///   and the Mac encodings stop at the first, thrown.
    /// - Throws: A cancellation (``ArchiveError/isCancellation``) if the task is cancelled before everything was
    ///   checked, whatever the format: the entries left unchecked are never reported as intact.
    @concurrent
    public func verify(options: ArchiveOptions = .init()) async throws(ArchiveError) -> [ArchiveFailure] {
        try await reading.verify(options: options)
    }
}
