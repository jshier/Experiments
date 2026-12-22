import Bytes
public import BytesAsync
import BytesCompression
public import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Settings for ``CabinetArchive/extract(into:options:)`` and ``CabinetArchive/verify(options:)``.
public struct CabinetExtractionOptions: Sendable {
    /// Creates options with the defaults below, for a machine with `resources` (this one, unless said).
    public init(resources: SystemResources = .current) {
        self.resources = resources
        disk = ExtractionSettings(resources: resources)
        decodingMemory = min(resources.decodedChunkMemory, 256 << 20)
        decoderMemory = resources.dictionaryMemory
    }

    /// The machine ``maxDecoders`` is chosen for when it's `nil`.
    public var resources: SystemResources
    /// Disk's settings for the extraction: writers, duplicates (`.keepLast` by default: the last in the cabinets' order, as cabextract leaves them),
    /// `stopsOnFirstFailure`, progress, timings.
    public var disk: ExtractionSettings
    /// The archive's own problems (``CabinetArchive/problems``) are the caller's to report: neither thrown nor among
    /// the failures.
    public var leavesProblems = false
    /// What to do when an item already exists at an entry's path.
    public var existingItems = ExistingItemPolicy.fail
    /// Apply the files' dates.
    public var restoresTimestamps = true
    /// The entries to extract, by ``CabinetEntry/index`` (`nil`: every one). Folders with none of them aren't decoded, the
    /// others as far as the last of them. (Cabinets have no links: `sources` are passed over.)
    public var subset: EntrySubset?
    /// The most folders decoded at once. `nil`: every core, fewer writing to a slow disk.
    public var maxDecoders: Int?
    /// The most memory decoded data waiting for its writers takes.
    public var decodingMemory: Int
    /// The most memory the decoders' windows take at once (up to 2 MiB each).
    public var decoderMemory: Int
    /// The unit decoded data is handed to the writers in, a multiple of 32 KiB. (Smaller in tests.)
    package var chunkSize = 1 << 20
    /// Called by a writer before it writes a file, with the entry's index (for tests: forcing an order).
    package var beforeWrite: (@Sendable (_ entry: Int) async -> Void)?
    /// Called by a folder's worker before it decodes, with the folder's index (for tests: writers waiting for it).
    package var beforeDecode: (@Sendable (_ folder: Int) async -> Void)?
    /// Called by verification before it decodes a folder (for tests: cancelling midway).
    package var beforeVerify: (@Sendable (_ folder: Int) async -> Void)?

    func decoders(into output: DecodedOutput, items: Int, memory: Int) -> Int {
        max(1, min(items, maxDecoders ?? resources.archiveDecoders(into: output, each: memory / max(1, items), within: decoderMemory)))
    }

    func includes(_ entry: Int) -> Bool {
        subset.map { $0.membership(of: entry) == .selected } ?? true
    }
}

/// An entry that failed, and why; or what's wrong with the set.
public struct CabinetExtractionFailure: Error, Sendable, CustomStringConvertible {
    /// The entry, or `nil` for one of the set's own ``CabinetArchive/problems``.
    public let entry: CabinetEntry?
    /// Where it was to be written, relative to the destination; for the set's, the cabinet's file name.
    public let path: FilePath
    public let error: CabinetError

    public var description: String { "\(path): \(error)" }
}

extension CabinetStorage {
    /// The set's problems, as failures.
    var problemFailures: [CabinetExtractionFailure] {
        problems.map { problem in
            let name: String = switch problem {
            case let .missingCabinet(cabinet, _), let .damagedCabinet(cabinet, _, _): cabinet
            default: ""
            }
            return CabinetExtractionFailure(entry: nil, path: FilePath(name), error: problem)
        }
    }
}

/// What an extraction did: every failure, and Disk's report (counts, bytes, what the volume couldn't hold, timings).
public struct CabinetSummary: Sendable {
    /// Every failure, in the archive's order, then the set's own problems (empty if everything was extracted from a whole set).
    public var failures: [CabinetExtractionFailure]
    public var report: ExtractionReport<CabinetError>

    public init(failures: [CabinetExtractionFailure] = [], report: ExtractionReport<CabinetError> = .init()) {
        self.failures = failures
        self.report = report
    }
}

public extension CabinetArchive {
    /// Extracts every entry into `destination`, a directory the caller opened, on a duplicate of its descriptor with cabinets'
    /// policies. Everything extracted gets the destination's quarantine.
    ///
    /// Each folder is decoded by a worker of its own, in parallel, and its files written as their bytes arrive. Files get their
    /// dates and modes: 0644, 0755 for one marked to run, no write bits for a read-only one, less the umask.
    ///
    /// What lies wholly in good cabinets is extracted whatever is wrong with the rest of the set.
    ///
    /// - Throws: The first failure, with ``CabinetExtractionOptions/disk``'s `stopsOnFirstFailure` (files extracted before it
    ///   stay; a file that failed is removed), or, when every file listed was extracted, the set's first problem; ``CabinetError/cancelled`` if the task is cancelled;
    ///   ``CabinetError/disk(_:)`` if the destination can't be used.
    @concurrent @discardableResult
    func extract(into destination: Destination, options: CabinetExtractionOptions = .init()) async throws(CabinetError) -> CabinetSummary {
        let target = try rethrowing(as: { CabinetError($0) }) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        }
        return try await CabinetExtractor.extract(storage, into: target, options: options)
    }

    /// Extracts every entry beneath `path`, made if needed (a relative path is resolved against the current
    /// directory). Nothing extracted gets a quarantine.
    @concurrent @discardableResult
    func extract(to path: FilePath, options: CabinetExtractionOptions = .init()) async throws(CabinetError) -> CabinetSummary {
        let target = try rethrowing(as: { CabinetError($0) }) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
        }
        return try await CabinetExtractor.extract(storage, into: target, options: options)
    }

    /// Cabinets' policies for a destination, with `quarantine` on everything extracted.
    internal static func destinationOptions(_ options: CabinetExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        // The modes planning computes, set as they are.
        destination.permissions = .exact
        destination.quarantine = quarantine
        return destination
    }
}

/// Which folders are decoded, and the tables their files are written from.
struct CabinetLayout {
    /// Each table's folder.
    var folders: [Int] = []
    var tables: [SolidStreamTable<CabinetError>] = []
    /// Per entry: its table and place there, or -1 (nothing to decode: empty, not selected, or failed).
    var places: [(table: Int32, file: Int32)]
    /// Entries more files over than ``SolidStreamTable/passes(of:chunkSize:reservation:maximumPasses:)`` takes.
    let excess: Set<Int>
    /// The entries, in the order their files are planned.
    let order: [Int]
    let pool: AsyncSegmentBufferPool
    let budget: AsyncOrderedByteBudget
    var decoders = 1
    let beforeDecode: (@Sendable (Int) async -> Void)?

    init(_ storage: CabinetStorage, options: CabinetExtractionOptions) {
        let records = storage.records
        let chunkSize = options.chunkSize
        precondition(chunkSize >= 32768 && chunkSize % 32768 == 0, "A chunk of whole blocks")
        let capacity = max(options.decodingMemory / chunkSize, 2)
        let reservation = min(capacity, 8)
        var rounds = [Self.round(storage, options, chunkSize: chunkSize, reservation: reservation, where: { _ in true })]
        // Files are planned in their tables' order, which the tables' progress needs: the cabinet's own, in every ordinary one.
        let planned = rounds[0].plans.lazy.flatMap(\.entries)
        let isOrdered = zip(planned, planned.dropFirst()).allSatisfy { $0 < $1 }
        if !isOrdered {
            // Elsewhere, entries of one name are planned as the directory lists them, whichever of them stays: the deciding ones in a
            // round of their own (their folders decoded again).
            let late = Self.lateDuplicates(storage, options)
            if !late.isEmpty {
                rounds = [false, true].map { isLate in
                    Self.round(storage, options, chunkSize: chunkSize, reservation: reservation) { late.contains($0) == isLate }
                }
            }
        }
        beforeDecode = options.beforeDecode
        places = Array(repeating: (-1, -1), count: records.count)
        let plans = rounds.count == 1 ? rounds[0].plans : rounds.flatMap(\.plans)
        excess = Set(rounds.lazy.flatMap(\.excess))
        pool = AsyncSegmentBufferPool(segments: plans.count, bufferSize: chunkSize, capacity: capacity, maximumReservation: reservation)
        budget = AsyncOrderedByteBudget(capacity: options.decoderMemory)
        decoders = options.decoders(into: .files, items: plans.count, memory: plans.reduce(0) { $0 + Self.memory(of: storage.folders[$1.folder]) })
        folders.reserveCapacity(plans.count)
        tables.reserveCapacity(plans.count)
        for (index, plan) in plans.enumerated() {
            folders.append(plan.folder)
            tables.append(SolidStreamTable(segment: index, files: plan.entries.map { records[$0].range }, pool: pool))
            for (place, entry) in plan.entries.enumerated() {
                places[entry] = (Int32(index), Int32(place))
            }
        }
        if isOrdered {
            order = records.indices.filter(options.includes)
        } else {
            order = rounds.flatMap { $0.plans.flatMap(\.entries) + $0.others }
        }
    }

    /// Entries planned together: each folder's passes, and the entries no table has (empty, or failing before they're read).
    private struct Round {
        var plans: [(folder: Int, entries: [Int])] = []
        var excess: [Int] = []
        var others: [Int] = []
    }

    /// The included entries that `isMember`, arranged.
    private static func round(
        _ storage: CabinetStorage, _ options: CabinetExtractionOptions, chunkSize: Int, reservation: Int, where isMember: (Int) -> Bool
    ) -> Round {
        let records = storage.records
        var round = Round()
        // The entries with bytes, by folder (a counting sort: entries come by folder but in cabinets made not to).
        var starts = [Int](repeating: 0, count: storage.folders.count + 1)
        func isNeeded(_ entry: Int) -> Bool {
            options.includes(entry) && isMember(entry) && records[entry].size > 0 && storage.failure(of: records[entry]) == nil
        }
        for entry in records.indices {
            if isNeeded(entry) {
                starts[Int(records[entry].folder) + 1] += 1
            } else if options.includes(entry), isMember(entry) {
                round.others.append(entry)
            }
        }
        for folder in storage.folders.indices {
            starts[folder + 1] += starts[folder]
        }
        var entries = [Int](repeating: 0, count: starts[storage.folders.count]), next = starts
        for entry in records.indices where isNeeded(entry) {
            let folder = Int(records[entry].folder)
            entries[next[folder]] = entry
            next[folder] += 1
        }
        for folder in storage.folders.indices where starts[folder] < starts[folder + 1] {
            let members = entries[starts[folder]..<starts[folder + 1]]
            let (passes, left) = SolidStreamTable<CabinetError>.passes(
                of: members.map { records[$0].range }, chunkSize: chunkSize, reservation: reservation
            )
            for pass in passes {
                round.plans.append((folder, pass.map { members[members.startIndex + $0] }))
            }
            round.excess += left.map { members[members.startIndex + $0] }
        }
        round.others += round.excess
        return round
    }

    /// Of the entries that may be one item (the same path but for case and composition: some volumes tell them apart, and then
    /// this costs only time), the ones to plan after the rest: each path's last, or all but its first when the first stays.
    private static func lateDuplicates(_ storage: CabinetStorage, _ options: CabinetExtractionOptions) -> Set<Int> {
        var last: [String: Int] = [:]
        var late: Set<Int> = []
        for entry in storage.records.indices where options.includes(entry) {
            let components = storage.path(of: entry).split(separator: "/").filter { $0 != "." && $0 != ".." }
            let path = components.joined(separator: "/").decomposedStringWithCanonicalMapping.lowercased()
            guard let earlier = last.updateValue(entry, forKey: path) else { continue }
            if options.disk.duplicates == .keepLast { late.remove(earlier) }
            late.insert(entry)
        }
        return late
    }

    static func memory(of folder: CabinetFolder) -> Int {
        (try? CabinetMethod(typeCompress: folder.typeCompress).decoderMemory) ?? 0
    }

    /// Decodes every table's folder, several at once, until their files are written or `stop()`.
    @concurrent
    func decode(_ storage: CabinetStorage, readsWhole: Bool) async {
        await forEachClaimed(tables.count, workers: decoders, state: { FolderReader(storage, readsWhole: readsWhole) }, onCancel: { stop() }) { index, reader in
            await decode(index, with: &reader)
        }
    }

    private nonisolated(nonsending) func decode(_ index: Int, with reader: inout FolderReader) async {
        if let beforeDecode { await beforeDecode(folders[index]) }
        let memory = Self.memory(of: reader.storage.folders[folders[index]])
        var started = false
        await tables[index].decode(within: budget, bytes: memory, stopped: .cancelled) { output throws(CabinetError) in
            if !started {
                try reader.start(folders[index])
                started = true
            }
            try reader.read(into: &output)
        }
    }

    /// Ends every wait: tables not decoded yet fail their files as cancelled.
    func stop() {
        pool.close()
        budget.close()
    }
}

/// Plans the entries, while the folders are decoded and written, and runs Disk's extraction.
enum CabinetExtractor {
    static func extract(_ storage: CabinetStorage, into target: Destination, options: CabinetExtractionOptions) async throws(CabinetError) -> CabinetSummary {
        let records = storage.records
        // The totals, from the headers, before anything is written.
        var expected = ExpectedWork()
        for entry in records.indices where options.includes(entry) {
            expected.addEntry(fileBytes: UInt64(records[entry].size))
        }
        let settings = options.disk.scheduled(for: expected)
        settings.progress?.addExpected(expected)
        let layout = CabinetLayout(storage, options: options)
        let source = CabinetContentSource(tables: layout.tables, storage: storage, beforeWrite: options.beforeWrite)
        var planFailures: [CabinetExtractionFailure] = []
        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: { CabinetError($0) }) {
            (planner: inout Planner<CabinetContentSource>) async throws(CabinetError) in
            try await withBackgroundWork {
                await layout.decode(storage, readsWhole: options.subset == nil)
            } stoppingWith: {
                layout.stop()
            } _: { () async throws(CabinetError) in
                var plan = Plan(storage: storage, layout: layout, options: options)
                for entry in layout.order {
                    if Task.isCancelled { throw .cancelled }
                    do throws(CabinetError) {
                        try await plan.add(entry, to: &planner)
                    } catch {
                        // Nothing will write it: its folder needn't be decoded for it.
                        source.release(Self.contents(entry, layout))
                        if options.disk.stops(for: error) { throw error }
                        let failed = CabinetEntries(storage: storage)[entry]
                        planFailures.append(CabinetExtractionFailure(entry: failed, path: FilePath(failed.path), error: error))
                    }
                }
            }
        }
        // Disk's failures (writing, making folders), with the source's own errors for what it failed.
        let entries = CabinetEntries(storage: storage)
        var failures = planFailures
        failures += report.entryFailures(count: records.count) { index, path, error in
            CabinetExtractionFailure(entry: entries[index], path: path, error: error)
        }
        failures.sort { $0.entry!.index < $1.entry!.index }
        // A set that isn't whole is a failure, though every file it lists was extracted.
        if !options.leavesProblems {
            if options.disk.stopsOnFirstFailure, let problem = storage.problems.first { throw problem }
            failures += storage.problemFailures
        }
        return CabinetSummary(failures: failures, report: report)
    }

    static func contents(_ entry: Int, _ layout: CabinetLayout) -> CabinetContentSource.Contents {
        let (table, file) = layout.places[entry]
        return CabinetContentSource.Contents(entry: Int32(entry), table: table, file: file)
    }

    /// What planning keeps from entry to entry: its paths' buffers and the dates' zone.
    struct Plan {
        let storage: CabinetStorage
        let layout: CabinetLayout
        let options: CabinetExtractionOptions
        let umask = UInt16(truncatingIfNeeded: Umask.current)
        var name: [UInt8] = []
        var path = [UInt8](repeating: 0, count: Int(PATH_MAX) * 2)
        var dates = DOSTimeConverter()

        /// Plans one file.
        mutating func add(_ entry: Int, to planner: inout Planner<CabinetContentSource>) async throws(CabinetError) {
            let record = storage.records[entry]
            name.removeAll(keepingCapacity: true)
            storage.appendPath(of: entry, to: &name)
            if let failure = storage.failure(of: record) { throw failure.named(String(decoding: name, as: UTF8.self)) }
            if layout.excess.contains(entry) {
                throw .invalidHeader("place in its folder (over too many other files) of '\(String(decoding: name, as: UTF8.self))'")
            }
            if path.count < name.count { path = [UInt8](repeating: 0, count: name.count * 2) }
            // A leading `/`, `.`, and `..` components are removed, as cabextract and 7-Zip remove them.
            let count = try rethrowing(as: { CabinetError($0) }) { () throws(DiskError) in
                try path.withOutputRawSpan(overwritingFrom: 0) { output throws(DiskError) in
                    try EntryPath.sanitize(name.span.bytes, into: &output)
                }
            }.count
            guard count > 0 else { throw .disk(.unsafePath(String(decoding: name, as: UTF8.self))) }
            var metadata = EntryMetadata(mode: mode(of: CabinetEntry.Attributes(rawValue: record.attributes)))
            if options.restoresTimestamps { metadata.times = EntryTimes(modification: record.time(&dates)) }
            let contents = CabinetExtractor.contents(entry, layout)
            try await rethrowingAsync(as: { CabinetError($0) }) { () throws(DiskError) in
                let path = try EntryPath(validating: path.span.bytes.extracting(0..<count))
                _ = try await planner.file(path, size: Int(record.size), contents: contents, metadata: metadata, tag: entry)
            }
        }

        /// The mode cabextract gives a file: executable when it's marked to run, not writable when read-only, less the umask.
        private func mode(of attributes: CabinetEntry.Attributes) -> UInt16 {
            var mode: UInt16 = attributes.contains(.executable) ? 0o755 : 0o644
            if attributes.contains(.readOnly) { mode &= ~0o222 }
            return mode & ~umask
        }
    }
}

/// Where Disk's writers get files' bytes: their folders' tables.
struct CabinetContentSource: ContentSource {
    typealias Failure = CabinetError

    struct Contents: Sendable {
        let entry: Int32
        /// The table and the file's place in it, or -1 for an empty file.
        let table: Int32
        let file: Int32
    }

    let tables: [SolidStreamTable<CabinetError>]
    let storage: CabinetStorage
    let beforeWrite: (@Sendable (Int) async -> Void)?

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<CabinetError>) {
        if let beforeWrite { await beforeWrite(Int(contents.entry)) }
        guard contents.table >= 0 else { return }
        do throws(EntryError<CabinetError>) {
            try await output.write(Int(contents.file), of: tables[Int(contents.table)])
        } catch {
            guard case let .source(failure) = error else { throw error }
            throw .source(failure.named(storage.path(of: Int(contents.entry))))
        }
    }

    func release(_ contents: Contents) {
        if contents.table >= 0 { tables[Int(contents.table)].releaseAll(Int(contents.file)) }
    }
}
