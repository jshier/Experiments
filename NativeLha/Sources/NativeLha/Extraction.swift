import Bytes
import BytesCompression
public import Disk

/// How ``LhaArchive/extract(into:options:)`` writes.
public struct LhaExtractionOptions: Sendable {
    public init() {}

    /// Disk's settings: writers, progress, duplicates, whether the first failure stops it. A later entry of a path replaces an
    /// earlier one by default, as LHA does (its archives are updated by appending).
    public var disk = {
        var settings = ExtractionSettings()
        settings.duplicates = .keepLast
        return settings
    }()

    /// The archive's own damage (``LhaArchive/damage``) is the caller's to report: neither thrown nor among the failures.
    public var leavesProblems = false
    public var existingItems = ExistingItemPolicy.fail
    /// Give items their dates.
    public var restoresTimestamps = true
    /// Only these entries, by index.
    public var subset: EntrySubset?
}

/// An entry that wasn't extracted.
public struct LhaExtractionFailure: Error, Sendable, CustomStringConvertible {
    /// The entry; `nil` for the archive's own damage (``LhaArchive/damage``), reported after its entries.
    public let entry: LhaEntry?
    public let path: FilePath
    public let error: LhaError

    public var description: String { "\(path): \(error)" }
}

/// What an extraction did.
public struct LhaSummary: Sendable {
    /// The entries that failed, in the archive's order, then the archive's damage.
    public var failures: [LhaExtractionFailure]
    /// Disk's account of what was written.
    public var report: ExtractionReport<LhaError>

    public init(failures: [LhaExtractionFailure] = [], report: ExtractionReport<LhaError> = .init()) {
        self.failures = failures
        self.report = report
    }
}

public extension LhaArchive {
    /// Extracts the archive into `destination`, every file decoded and checked by the writer that writes it.
    ///
    /// An entry that fails (a method without a decoder, damage, an unsafe path) is reported in the summary, and the rest is
    /// extracted, unless `options.disk.stopsOnFirstFailure`. A file whose contents don't check is removed.
    ///
    /// - Throws: What stops all of it: ``LhaError/cancelled``, ``LhaError/disk(_:)``, or the first failure if asked.
    @concurrent @discardableResult
    func extract(into destination: Destination, options: LhaExtractionOptions = .init()) async throws(LhaError) -> LhaSummary {
        let target = try rethrowing(as: { LhaError($0) }) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        }
        return try await LhaExtractor.extract(self, into: target, options: options)
    }

    /// Extracts the archive into the directory at `path`, made if it isn't there: ``extract(into:options:)``.
    @concurrent @discardableResult
    func extract(to path: FilePath, options: LhaExtractionOptions = .init()) async throws(LhaError) -> LhaSummary {
        let target = try rethrowing(as: { LhaError($0) }) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
        }
        return try await LhaExtractor.extract(self, into: target, options: options)
    }

    internal static func destinationOptions(_ options: LhaExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        destination.permissions = .umask
        destination.quarantine = quarantine
        return destination
    }
}

enum LhaExtractor {
    static func extract(_ archive: LhaArchive, into target: Destination, options: LhaExtractionOptions) async throws(LhaError) -> LhaSummary {
        let records = archive.records
        // The totals, from the headers, before anything is written.
        var expected = ExpectedWork()
        for position in records.indices {
            if let subset = options.subset, subset.membership(of: position) != .selected { continue }
            let record = records[position]
            if record.kind == .file {
                expected.addEntry(fileBytes: UInt64(archive.forks(of: record).data + archive.forks(of: record).resource))
            } else {
                expected.addEntry(fileBytes: nil)
            }
        }
        // Clamped as Disk starts them, so the source's per-writer slots match.
        let settings = options.disk.scheduled(for: expected)
        settings.progress?.addExpected(expected)
        let source = LhaContentSource(archive: archive, writers: settings.writers, readsWhole: options.subset == nil)
        var planFailures: [LhaExtractionFailure] = []
        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: LhaError.init) {
            (planner: inout Planner<LhaContentSource>) async throws(LhaError) in
            // The Finder information's blob is reused.
            var blob = ExtendedAttributeBlob()
            for position in records.indices {
                if Task.isCancelled { throw .cancelled }
                if let subset = options.subset, subset.membership(of: position) != .selected { continue }
                do throws(LhaError) {
                    try await plan(position, of: archive, options: options, blob: &blob, &planner)
                } catch {
                    let entry = archive.entries[position]
                    if options.disk.stops(for: error) { throw error.named(entry.path) }
                    planFailures.append(LhaExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path)))
                }
            }
        }
        // Disk's failures (writing, making folders), with the source's own errors for what it failed.
        var failures = planFailures
        failures += report.entryFailures(count: records.count) { index, path, error in
            LhaExtractionFailure(entry: archive.entries[index], path: path, error: error)
        }
        failures.sort { ($0.entry?.index ?? .max) < ($1.entry?.index ?? .max) }
        // With a selection too: what's past the damage may be in it.
        if let damage = archive.damage, !options.leavesProblems {
            if options.disk.stopsOnFirstFailure { throw damage }
            failures.append(LhaExtractionFailure(entry: nil, path: archive.path, error: damage))
        }
        return LhaSummary(failures: failures, report: report)
    }

    static func plan(
        _ position: Int, of archive: LhaArchive, options: LhaExtractionOptions, blob: inout ExtendedAttributeBlob,
        _ planner: inout Planner<LhaContentSource>
    ) async throws(LhaError) {
        let record = archive.records[position]
        var metadata = EntryMetadata(mode: record.mode.map { $0 & UnixMode.permissions })
        if options.restoresTimestamps { metadata.times = EntryTimes(modification: record.modified, creation: record.created) }
        // The archive's own folder, stored as an entry without a name: nothing to make.
        if record.path.isEmpty, record.kind == .directory { return }
        guard record.kind != .symbolicLink || !record.target.isEmpty else {
            throw .invalidHeader("link '\(archive.path(of: position))', which names no target")
        }
        // A file it can't read fails here, before anything is made.
        if record.kind == .file { try check(record) }
        try await rethrowingAsync(as: { LhaError($0) }) { () async throws(DiskError) in
            let path = try EntryPath(validating: archive.names.span.bytes.extracting(record.path))
            switch record.kind {
            case .directory:
                _ = try planner.directory(path, metadata: metadata, tag: position)
            case .symbolicLink:
                // A link's own mode isn't one.
                metadata.mode = nil
                _ = try planner.symbolicLink(path, target: archive.names.span.bytes.extracting(record.target), metadata: metadata, tag: position)
            case .file:
                let mac = record.mac >= 0 ? archive.macFiles[Int(record.mac)] : nil
                let hasFinderInfo = mac.map { !$0.finderInfo.isZero } ?? false
                let token = try await planner.file(
                    path, size: mac?.data.count ?? record.size, contents: Int32(position), metadata: metadata, attachments: hasFinderInfo,
                    resourceForkSize: mac?.resource.count ?? 0, tag: position
                )
                if hasFinderInfo, let mac {
                    blob.removeAll(keepingCapacity: true)
                    blob.append(mac.finderInfo)
                    try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token)
                }
            }
        }
    }

    /// Fails for a file nothing here can read.
    static func check(_ record: Record) throws(LhaError) {
        guard record.payloadToRead != nil else { throw .unsupportedMethod(record.method, "") }
        guard !record.isTruncated else { throw .truncated("") }
    }
}

extension LhaArchive {
    /// The sizes of an entry's data and resource forks.
    func forks(of record: Record) -> (data: Int, resource: Int) {
        guard record.mac >= 0 else { return (record.size, 0) }
        let mac = macFiles[Int(record.mac)]
        return (mac.data.count, mac.resource.count)
    }
}

/// Writes entries' contents for Disk: each writer its own decoders.
struct LhaContentSource: ContentSource {
    typealias Failure = LhaError
    /// An entry's index.
    typealias Contents = Int32

    let archive: LhaArchive
    let pumps: WriterLocal<PayloadPump>

    init(archive: LhaArchive, writers: Int, readsWhole: Bool) {
        self.archive = archive
        pumps = WriterLocal(writers: writers) { PayloadPump(readsWhole: readsWhole) }
    }

    func write(_ contents: Int32, to output: inout FileOutput) async throws(EntryError<LhaError>) {
        let position = Int(contents)
        let record = archive.records[position]
        let pump = pumps.slot(for: output).value
        do throws(EntryError<LhaError>) {
            guard let payload = record.payloadToRead else { throw .source(.unsupportedMethod(record.method, "")) }
            let crc: UInt16
            if record.mac >= 0 {
                var forks = ForkRouter(archive.macFiles[Int(record.mac)])
                crc = try await pump.pump(payload, of: archive.file, checksum: CRC16ARC.self, failure: { .source(LhaError($0)) }) {
                    (piece: RawSpan) async throws(EntryError<LhaError>) in
                    let (data, resource) = forks.route(piece)
                    if data.byteCount > 0 { try await EntryError<LhaError>.fromDisk { () async throws(DiskError) in try await output.write(data) } }
                    if resource.byteCount > 0 {
                        try await EntryError<LhaError>.fromDisk { () async throws(DiskError) in try await output.writeResourceFork(resource) }
                    }
                }
            } else {
                crc = try await pump.pump(payload, of: archive.file, checksum: CRC16ARC.self, failure: { .source(LhaError($0)) }) {
                    (piece: RawSpan) async throws(EntryError<LhaError>) in
                    try await EntryError<LhaError>.fromDisk { () async throws(DiskError) in try await output.write(piece) }
                }
            }
            // After the last write: a failure removes the file.
            if let stored = record.crc, stored != crc { throw .source(.crcMismatch("", expected: stored, actual: crc)) }
        } catch {
            guard case let .source(failure) = error else { throw error }
            // Named only on failure.
            throw .source(failure.named(archive.path(of: position)))
        }
    }

    func release(_: Int32) {}
}

/// Cuts a Mac file's decoded pieces into its forks' bytes.
struct ForkRouter {
    let file: MacFile
    private var position = 0

    init(_ file: MacFile) {
        self.file = file
    }

    /// The parts of the next piece that are the data fork's and the resource fork's.
    @_lifetime(copy piece)
    mutating func route(_ piece: RawSpan) -> (data: RawSpan, resource: RawSpan) {
        let start = position
        position += piece.byteCount
        func part(_ fork: Range<Int>) -> Range<Int> {
            let part = fork.clamped(to: start..<position)
            return (part.lowerBound - start)..<(part.upperBound - start)
        }
        return (piece.extracting(part(file.data)), piece.extracting(part(file.resource)))
    }
}
