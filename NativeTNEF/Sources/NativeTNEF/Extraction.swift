import Bytes
import BytesCompression
public import Disk

/// How ``TNEFArchive/extract(into:options:)`` writes.
public struct TNEFExtractionOptions: Sendable {
    public init() {}

    /// Disk's settings: writers, progress, duplicates, whether the first failure stops it. The archive's paths are already
    /// its own (names that collide are numbered).
    public var disk = ExtractionSettings()

    /// The archive's own damage (``TNEFArchive/damage``) is the caller's to report: neither thrown nor among the failures.
    public var leavesProblems = false
    public var existingItems = ExistingItemPolicy.fail
    /// Give items their dates.
    public var restoresTimestamps = true
    /// Only these entries, by index.
    public var subset: EntrySubset?
}

/// An entry that wasn't extracted.
public struct TNEFExtractionFailure: Error, Sendable, CustomStringConvertible {
    /// The entry; `nil` for the archive's own damage (``TNEFArchive/damage``), reported after its entries.
    public let entry: TNEFEntry?
    public let path: FilePath
    public let error: TNEFError

    public var description: String { "\(path): \(error)" }
}

/// What an extraction did.
public struct TNEFSummary: Sendable {
    /// The entries that failed, in the archive's order, then the archive's damage.
    public var failures: [TNEFExtractionFailure]
    /// Disk's account of what was written.
    public var report: ExtractionReport<TNEFError>

    public init(failures: [TNEFExtractionFailure] = [], report: ExtractionReport<TNEFError> = .init()) {
        self.failures = failures
        self.report = report
    }
}

public extension TNEFArchive {
    /// Extracts the attachments into `destination`, each written and summed by a writer.
    ///
    /// An entry that fails is reported in the summary, and the rest is extracted, unless `options.disk.stopsOnFirstFailure`.
    /// A file whose bytes don't add up is removed.
    ///
    /// - Throws: What stops all of it: ``TNEFError/cancelled``, ``TNEFError/disk(_:)``, or the first failure if asked.
    @concurrent @discardableResult
    func extract(into destination: Destination, options: TNEFExtractionOptions = .init()) async throws(TNEFError) -> TNEFSummary {
        let target = try rethrowing(as: { TNEFError($0) }) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        }
        return try await TNEFExtractor.extract(self, into: target, options: options)
    }

    /// Extracts into the directory at `path`, made if it isn't there: ``extract(into:options:)``.
    @concurrent @discardableResult
    func extract(to path: FilePath, options: TNEFExtractionOptions = .init()) async throws(TNEFError) -> TNEFSummary {
        let target = try rethrowing(as: { TNEFError($0) }) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
        }
        return try await TNEFExtractor.extract(self, into: target, options: options)
    }

    internal static func destinationOptions(_ options: TNEFExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        destination.permissions = .umask
        destination.quarantine = quarantine
        return destination
    }
}

extension TNEFError {
    init(_ error: DiskError) {
        self = error == .cancelled ? .cancelled : .disk(error)
    }

    /// A payload's error, naming no entry yet (``named(_:)``). Stored bytes can only be cut short.
    init(_ error: PayloadError) {
        self = error == .cancelled ? .cancelled : .truncated("")
    }
}

extension Record {
    /// An entry's data as a payload: stored.
    var payloadToRead: Payload { Payload(range: payload, format: nil, size: payload.count) }
}

enum TNEFExtractor {
    static func extract(_ archive: TNEFArchive, into target: Destination, options: TNEFExtractionOptions) async throws(TNEFError) -> TNEFSummary {
        let records = archive.records
        var expected = ExpectedWork()
        for position in records.indices {
            if let subset = options.subset, subset.membership(of: position) != .selected { continue }
            let record = records[position]
            expected.addEntry(fileBytes: record.kind == .file ? UInt64(record.payload.count) : nil)
        }
        let settings = options.disk.scheduled(for: expected)
        settings.progress?.addExpected(expected)
        let source = TNEFContentSource(archive: archive, writers: settings.writers, readsWhole: options.subset == nil)
        var planFailures: [TNEFExtractionFailure] = []
        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: TNEFError.init) {
            (planner: inout Planner<TNEFContentSource>) async throws(TNEFError) in
            for position in records.indices {
                if Task.isCancelled { throw .cancelled }
                if let subset = options.subset, subset.membership(of: position) != .selected { continue }
                do throws(TNEFError) {
                    try await plan(position, of: archive, options: options, &planner)
                } catch {
                    let entry = archive.entries[position]
                    if options.disk.stops(for: error) { throw error.named(entry.path) }
                    planFailures.append(TNEFExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path)))
                }
            }
        }
        var failures = planFailures
        failures += report.entryFailures(count: records.count) { index, path, error in
            TNEFExtractionFailure(entry: archive.entries[index], path: path, error: error)
        }
        failures.sort { ($0.entry?.index ?? .max) < ($1.entry?.index ?? .max) }
        if let damage = archive.damage, !options.leavesProblems {
            if options.disk.stopsOnFirstFailure { throw damage }
            failures.append(TNEFExtractionFailure(entry: nil, path: archive.path, error: damage))
        }
        return TNEFSummary(failures: failures, report: report)
    }

    static func plan(
        _ position: Int, of archive: TNEFArchive, options: TNEFExtractionOptions, _ planner: inout Planner<TNEFContentSource>
    ) async throws(TNEFError) {
        let record = archive.records[position]
        var metadata = EntryMetadata(mode: nil)
        if options.restoresTimestamps { metadata.times = EntryTimes(modification: record.modified, creation: record.created) }
        // A file cut short fails here, before anything is made.
        if record.isTruncated, record.kind == .file { throw .truncated("") }
        if let lack = record.lack { throw lack.error }
        try await rethrowingAsync(as: { TNEFError($0) }) { () async throws(DiskError) in
            let path = try EntryPath(validating: archive.names.span.bytes.extracting(record.path))
            switch record.kind {
            case .directory:
                _ = try planner.directory(path, metadata: metadata, tag: position)
            case .file:
                _ = try await planner.file(path, size: record.payload.count, contents: Int32(position), metadata: metadata, tag: position)
            }
        }
    }
}

/// Writes entries' contents for Disk.
struct TNEFContentSource: ContentSource {
    typealias Failure = TNEFError
    /// An entry's index.
    typealias Contents = Int32

    let archive: TNEFArchive
    let pumps: WriterLocal<PayloadPump>

    init(archive: TNEFArchive, writers: Int, readsWhole: Bool) {
        self.archive = archive
        pumps = WriterLocal(writers: writers) { PayloadPump(readsWhole: readsWhole) }
    }

    func write(_ contents: Int32, to output: inout FileOutput) async throws(EntryError<TNEFError>) {
        let position = Int(contents)
        let record = archive.records[position]
        let pump = pumps.slot(for: output).value
        do throws(EntryError<TNEFError>) {
            let sum = try await pump.pump(record.payloadToRead, of: archive.file, checksum: AttributeSum.self, failure: { .source(TNEFError($0)) }) {
                (piece: RawSpan) async throws(EntryError<TNEFError>) in
                try await EntryError<TNEFError>.fromDisk { () async throws(DiskError) in try await output.write(piece) }
            }
            // After the last write: a failure removes the file.
            if record.hasSum, sum != record.sum { throw .source(.checksumMismatch("", expected: record.sum, actual: sum)) }
        } catch {
            guard case let .source(failure) = error else { throw error }
            throw .source(failure.named(archive.path(of: position)))
        }
    }

    func release(_: Int32) {}
}
