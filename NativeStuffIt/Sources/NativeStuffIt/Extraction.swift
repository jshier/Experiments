import Bytes
import BytesCompression
import BytesCrypto
public import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Settings for ``StuffItArchive/extract(into:options:)``.
public struct StuffItExtractionOptions: Sendable {
    /// Creates options with the defaults below.
    public init() {}

    /// Disk's settings: the writers (each decodes its files' forks), the file-system width, stopping at the first
    /// failure (on by default) or recording failures and going on, duplicates, progress, and timings.
    public var disk = ExtractionSettings()
    /// What to do when an item already exists at an entry's path (fail, replace, skip).
    public var existingItems = ExistingItemPolicy.fail
    /// Apply the archive's creation and modification dates to files and folders.
    public var restoresTimestamps = true
    /// The password, for encrypted forks (``StuffItArchive/passwordMatches(_:)`` checks it first).
    public var password: String?
    /// The entries to extract, by ``StuffItEntry/index`` (`nil`: every entry). Others aren't checked (a missing
    /// password or an unsupported method of theirs fails nothing), planned, announced, or counted, and a symbolic
    /// link's target isn't decoded unless it's selected; a StuffIt X stream is shared only among selected files (one
    /// with a single selected file is decoded by that file alone, up to its fork). Folders above a selected entry are
    /// made with default metadata. StuffIt has no links by path: `sources` are passed over.
    public var subset: EntrySubset?
    /// Given the extraction's ``SolidStreams`` before any file is written (tests: what it holds once the extraction ends).
    package var observesSolidStreams: (@Sendable (SolidStreams) -> Void)?
}

/// An entry that failed to extract, and why.
public struct StuffItExtractionFailure: Error, Sendable, CustomStringConvertible {
    /// The entry that failed.
    public let entry: StuffItEntry
    /// Where it was to be written, relative to the destination.
    public let path: FilePath
    /// Why.
    public let error: StuffItError

    /// `path: error`.
    public var description: String { "\(path): \(error)" }
}

/// What an extraction did: every failure, and Disk's report.
public struct StuffItSummary: Sendable {
    /// Every failure, in archive order (empty if everything was extracted).
    public var failures: [StuffItExtractionFailure]
    /// Disk's report of the extraction.
    public var report: ExtractionReport<StuffItError>

    /// A summary of `failures` and Disk's `report`.
    public init(failures: [StuffItExtractionFailure] = [], report: ExtractionReport<StuffItError> = .init()) {
        self.failures = failures
        self.report = report
    }
}

extension StuffItError {
    /// The same failure, now known to concern the entry at `path`: every error ``ForkReader`` throws, given an empty path
    /// (the walks name an entry only when it fails).
    func named(_ path: String) -> StuffItError {
        switch self {
        case let .unsupportedMethod(method, _): .unsupportedMethod(method, path)
        case .encrypted: .encrypted(path)
        case .passwordRequired: .passwordRequired(path)
        case .incorrectPassword: .incorrectPassword(path)
        case let .crcMismatch(_, expected, actual): .crcMismatch(path, expected: expected, actual: actual)
        case let .sharedCRCMismatch(_, expected, actual): .sharedCRCMismatch(path, expected: expected, actual: actual)
        case .otherForkUnreadable: .otherForkUnreadable(path)
        case .otherVolume: .otherVolume(path)
        case let .decoding(error, _): .decoding(error, path)
        case .truncated: .truncated("the data of '\(path)'")
        case let .invalidHeader(what): .invalidHeader(what.replacing("''", with: "'\(path)'")) // The reader's message, naming the entry.
        default: self
        }
    }
}

public extension StuffItArchive {
    /// Extracts every entry into `destination`, a directory the caller opened (a staging directory an app publishes),
    /// on a duplicate of its descriptor with this format's policies. Everything extracted gets the destination's
    /// quarantine.
    ///
    /// Folders are made as planned; files are written in parallel, each by a writer that decodes its forks (the
    /// resource fork to `com.apple.ResourceFork`), with its Finder information (type, creator, flags) in
    /// `com.apple.FinderInfo` and its dates; folders' metadata last. Modes are 0666 for files and 0777 for folders less
    /// the umask.
    ///
    /// - Throws: The first failure, with ``StuffItExtractionOptions/disk``'s `stopsOnFirstFailure` (files extracted
    ///   before it stay; a file that failed is removed); ``StuffItError/cancelled`` if the task is cancelled;
    ///   ``StuffItError/disk(_:)`` if the destination can't be used.
    @concurrent @discardableResult
    func extract(into destination: Destination, options: StuffItExtractionOptions = .init()) async throws(StuffItError) -> StuffItSummary {
        let target = try rethrowing(as: { StuffItError($0) }) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        }
        return try await StuffItExtractor.extract(self, into: target, options: options)
    }

    /// Extracts every entry beneath `path`, made if needed (a relative path is resolved against the current
    /// directory). Nothing extracted gets a quarantine.
    @concurrent @discardableResult
    func extract(to path: FilePath, options: StuffItExtractionOptions = .init()) async throws(StuffItError) -> StuffItSummary {
        let target = try rethrowing(as: { StuffItError($0) }) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
        }
        return try await StuffItExtractor.extract(self, into: target, options: options)
    }

    /// This format's policies for a destination, with `quarantine` on everything extracted.
    internal static func destinationOptions(_ options: StuffItExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        destination.permissions = .umask
        destination.quarantine = quarantine
        return destination
    }
}

/// Plans the entries and runs Disk's extraction.
enum StuffItExtractor {
    static func extract(_ archive: StuffItArchive, into target: Destination, options: StuffItExtractionOptions) async throws(StuffItError) -> StuffItSummary {
        let entries = archive.entries
        // The totals, from the headers, before anything is written: both forks of every file.
        var expected = ExpectedWork()
        for position in entries.indices {
            if let subset = options.subset, subset.membership(of: position) != .selected { continue }
            if archive.records[position].isDirectory || archive.records[position].isLink {
                expected.addEntry(fileBytes: nil)
            } else {
                let forks = entries.forks(of: position)
                expected.addEntry(fileBytes: UInt64((forks.data?.size ?? 0) + (forks.resource?.size ?? 0)))
            }
        }
        // Clamped as Disk starts them, so the source's per-writer slots match.
        let settings = options.disk.scheduled(for: expected)
        settings.progress?.addExpected(expected)
        let password = options.password.map(StuffItArchive.secretPassword)
        let source = StuffItContentSource(archive: archive, writers: settings.writers, password: password, subset: options.subset)
        options.observesSolidStreams?(source.solid)
        var planFailures: [StuffItExtractionFailure] = []
        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: StuffItError.init) {
            (planner: inout Planner<StuffItContentSource>) async throws(StuffItError) in
            // Paths stay bytes, one buffer for every entry; the Finder information's blob is reused too.
            var walker = PathWalker()
            var blob = ExtendedAttributeBlob()
            // Links' targets are decoded here (StuffIt X's, rare): a reader made for the first.
            var links: ForkReader?
            var dates = LocalTimeConverter()
            for position in entries.indices {
                if Task.isCancelled { throw .cancelled }
                // Not selected: not checked, planned, or announced (the walker builds a path whose folders it skipped from the top).
                if let subset = options.subset, subset.membership(of: position) != .selected { continue }
                walker.move(to: position, in: entries)
                do throws(StuffItError) {
                    try await plan(position, of: entries, path: walker.path, options: options, blob: &blob, links: &links, dates: &dates, password: password, &planner)
                } catch {
                    let entry = entries[position]
                    if options.disk.stops(for: error) { throw error.named(entry.path) }
                    planFailures.append(StuffItExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path)))
                }
            }
        }
        // Disk's failures (writing, making folders), with the source's own errors for what it failed.
        var failures = planFailures
        failures += report.entryFailures(count: entries.count) { index, path, error in
            StuffItExtractionFailure(entry: entries[index], path: path, error: error)
        }
        failures.sort { $0.entry.index < $1.entry.index }
        return StuffItSummary(failures: failures, report: report)
    }

    /// One entry: a folder, or a file whose writer decodes its forks. Its errors name no entry (the caller names a
    /// failure).
    static func plan(
        _ position: Int, of entries: StuffItEntries, path bytes: [UInt8], options: StuffItExtractionOptions, blob: inout ExtendedAttributeBlob,
        links: inout ForkReader?, dates: inout LocalTimeConverter,
        password: SecretBytes?,
        _ planner: inout Planner<StuffItContentSource>
    ) async throws(StuffItError) {
        let isDirectory = entries.archive.records[position].isDirectory
        var metadata = EntryMetadata()
        if options.restoresTimestamps {
            let (creation, modification) = entries.times(of: position, &dates)
            metadata.times = EntryTimes(modification: modification, creation: creation)
        }
        let finderInfo = entries.finderInfo(of: position)
        let hasFinderInfo = !finderInfo.isZero
        // Forks it can't read fail here, before a file is made.
        let forks = entries.forks(of: position)
        try check(forks.resource, in: entries.archive, password: password)
        try check(forks.data, in: entries.archive, password: password)
        if entries.archive.records[position].isLink, let fork = forks.data {
            // A target no longer than a path; decoded now, made after everything else.
            guard fork.size < Int(PATH_MAX) else { throw .invalidHeader("a link target of \(fork.size) bytes") }
            if links == nil { links = ForkReader() }
            var target: [UInt8] = []
            target.reserveCapacity(fork.size)
            try await links!.decode(fork, of: "", in: entries.archive, password: password) { (piece: RawSpan) throws(StuffItError) in
                target.append(copying: piece)
            }
            _ = try rethrowing(as: { StuffItError($0) }) { () throws(DiskError) in
                try planner.symbolicLink(EntryPath(validating: bytes.span.bytes), target: target.span.bytes, metadata: metadata, tag: position)
            }
            return
        }
        try await rethrowingAsync(as: { StuffItError($0) }) { () throws(DiskError) in
            let path = try EntryPath(validating: bytes.span.bytes)
            blob.removeAll(keepingCapacity: true)
            if hasFinderInfo { blob.append(finderInfo) }
            if isDirectory {
                let token = try planner.directory(path, metadata: metadata, attachments: hasFinderInfo, tag: position)
                if hasFinderInfo { try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token) }
            } else {
                try await planner.file(
                    path, size: forks.data?.size ?? 0,
                    contents: StuffItContentSource.Contents(entry: Int32(position), resourceFork: forks.resource, dataFork: forks.data),
                    metadata: metadata, extendedAttributes: blob.bytes.span.bytes, resourceForkSize: forks.resource?.size ?? 0, tag: position
                )
            }
        }
    }

    /// Refuses a fork that can't be read: encrypted without the password (or in a way this can't decrypt), or a method
    /// without a decoder.
    static func check(_ fork: StuffItFork?, in archive: StuffItArchive, password: SecretBytes?) throws(StuffItError) {
        var cipher = try checkedCipher(fork, in: archive, password: password)
        if cipher != nil { secureZero(&cipher) }
    }

    /// ``check(_:in:password:)``, returning an encrypted fork's cipher (`nil` for others), so a reader that goes on to
    /// decode the fork (the contents read) derives its key once.
    static func checkedCipher(_ fork: StuffItFork?, in archive: StuffItArchive, password: SecretBytes?) throws(StuffItError) -> ForkCipher? {
        guard let fork else { return nil }
        if fork.isElsewhere { throw .otherVolume("") }
        var cipher: ForkCipher?
        // What's returned is a copy.
        defer { if cipher != nil { secureZero(&cipher) } }
        if fork.isEncrypted {
            if fork.stream >= 0 { throw .encrypted("") }
            cipher = try archive.cipher(for: fork, password: password, path: "")
        }
        if fork.stream >= 0 {
            _ = try ForkReader.format(of: archive.streams[Int(fork.stream)], method: fork.method, path: "")
            return cipher
        }
        if fork.method != .stored, fork.decompression == nil {
            throw .unsupportedMethod(fork.method, "")
        }
        return cipher
    }
}
