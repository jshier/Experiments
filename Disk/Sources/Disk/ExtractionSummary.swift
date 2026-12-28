// What an archive format's extraction gives its caller, the same for each: the entries that failed, as the archive's own
// entries with the format's own errors, and Disk's report.

/// An entry of an archive that failed to extract or verify, and why.
///
/// `Entry` is the format's entry, or an optional one where a failure may be about the archive itself (a set's missing
/// volume, damage between the entries): its ``entry`` is `nil` then, and ``path`` says what it's about.
public struct EntryExtractionFailure<Entry: Sendable, Failure: Error>: Error, CustomStringConvertible {
    /// The entry that failed.
    public let entry: Entry
    /// Where it was to be written, relative to the destination.
    public let path: FilePath
    /// Why.
    public let error: Failure

    public init(entry: Entry, path: FilePath, error: Failure) {
        self.entry = entry
        self.path = path
        self.error = error
    }

    /// `path: error`.
    public var description: String { "\(path): \(error)" }
}

/// What an extraction did: every failure, and Disk's report (counts, bytes, what the volume couldn't hold, timings).
public struct ExtractionSummary<EntryFailure: Error, SourceFailure: Error>: Sendable {
    /// Every failure, in the archive's order, then what's wrong with the archive itself where the format says it here
    /// (empty if everything was extracted).
    public var failures: [EntryFailure]
    /// Disk's report of the extraction (its own `failures` are the raw ones ``failures`` describes).
    public var report: ExtractionReport<SourceFailure>

    /// A summary of `failures` and Disk's `report`.
    public init(failures: [EntryFailure] = [], report: ExtractionReport<SourceFailure> = .init()) {
        self.failures = failures
        self.report = report
    }
}

public extension Extraction {
    /// Plans an archive's entries one after another, in its order, and writes them:
    /// ``run(into:source:settings:mappingDisk:_:)`` for a format whose entries are planned each on its own.
    ///
    /// An entry whose planning fails is recorded and the rest goes on, unless `settings` stop for its error
    /// (``ExtractionSettings/stops(for:)``). What failed later (writing, making folders) is added from Disk's report.
    ///
    /// - Parameters:
    ///   - target: Where to; closed on every path.
    ///   - source: Where the contents come from.
    ///   - settings: Disk's settings, as ``ExtractionSettings/scheduled(for:)`` gives them.
    ///   - indices: The archive's entries: the tag of each is its index.
    ///   - subset: The entries to extract (`nil`: all).
    ///   - failure: The format's failure for an entry's index and an error. The path is Disk's, where the entry was to be
    ///     written, or `nil` when planning failed: then it's the entry's own, and the error may not name the entry yet.
    ///   - plan: Plans one entry, by its index.
    /// - Returns: The failures in the archive's order, and Disk's report.
    /// - Throws: The first failure with ``ExtractionSettings/stopsOnFirstFailure``; the format's `cancelled`; Disk's errors as
    ///   the format's.
    @export(implementation) @concurrent
    static func run<Source: ContentSource, Entry: Sendable>(
        into target: Destination, source: Source, settings: ExtractionSettings, planning indices: Range<Int>, of subset: EntrySubset?,
        failure: (_ index: Int, _ path: FilePath?, _ error: Source.Failure) -> EntryExtractionFailure<Entry, Source.Failure>,
        _ plan: (_ index: Int, _ planner: inout Planner<Source>) async throws(Source.Failure) -> Void
    ) async throws(Source.Failure) -> ExtractionSummary<EntryExtractionFailure<Entry, Source.Failure>, Source.Failure> where Source.Failure: DiskFailing {
        var failures: [(index: Int, failure: EntryExtractionFailure<Entry, Source.Failure>)] = []
        let report = try await run(into: target, source: source, settings: settings, mappingDisk: { Source.Failure($0) }) {
            (planner: inout Planner<Source>) async throws(Source.Failure) in
            for index in indices {
                if Task.isCancelled { throw .cancelled }
                // Not selected: not checked, planned, or announced.
                if let subset, subset.membership(of: index) != .selected { continue }
                do throws(Source.Failure) {
                    try await plan(index, &planner)
                } catch {
                    let failed = failure(index, nil, error)
                    if settings.stops(for: error) { throw failed.error }
                    failures.append((index, failed))
                }
            }
        }
        // Disk's failures, with the source's own errors for what it failed.
        failures += report.entryFailures(count: indices.upperBound) { index, path, error in (index, failure(index, path, error)) }
        failures.sort { $0.index < $1.index }
        return ExtractionSummary(failures: failures.map(\.failure), report: report)
    }
}
