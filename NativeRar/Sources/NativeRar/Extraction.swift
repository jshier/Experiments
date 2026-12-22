internal import Bytes
public import BytesAsync
public import Disk
#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#endif

/// Something that happened while planning an extraction, for progress reporting: events arrive in archive order, as
/// each entry is planned, before its file is written.
public enum RarExtractionEvent: Sendable {
    /// A directory will be made at `path`, relative to the destination.
    case creatingDirectory(RarEntry, path: FilePath)
    /// A file (or a file copy) will be written (files are written in parallel after planning: this precedes the write).
    case extracting(RarEntry, path: FilePath)
    /// A symbolic link will be made (after the files), pointing at `destination`.
    case linking(RarEntry, path: FilePath, destination: String)
    /// A hard link will be made (after the files) to the file at `destination`, relative to the destination.
    case hardLinking(RarEntry, path: FilePath, destination: FilePath)
    /// The entry isn't extracted: an older version of a file (`rar a -ver`), a symbolic link whose target leaves the
    /// destination (unrar's rule: absolute, or more `..` than the link has directories above it), or a directory whose
    /// name has nothing left once cleaned.
    case skipped(RarSkippedEntry)
    /// The entry's name was absolute or had `..` components, which were removed: it's extracted to `path`.
    case pathAdjusted(RarEntry, path: FilePath)
}

/// Why an entry wasn't extracted.
public enum RarSkipReason: Sendable, Hashable {
    /// An older version of a file (unrar extracts them only with `-ver`).
    case olderVersion
    /// A symbolic link whose target leaves the destination.
    case unsafeLink
    /// A directory named nothing once its name is cleaned (`.`, `/`): the destination itself.
    case emptyName
}

/// An entry extraction skipped, and why (``RarExtractionEvent/skipped(_:)``, ``RarSummary/skipped``).
public struct RarSkippedEntry: Sendable, Hashable {
    /// The entry not extracted.
    public let entry: RarEntry
    /// Why.
    public let reason: RarSkipReason

    /// `entry`, skipped for `reason`.
    public init(entry: RarEntry, reason: RarSkipReason) {
        self.entry = entry
        self.reason = reason
    }
}

/// What planning tells its caller: each entry's event. Called serially, in archive order, on the planning task.
public struct RarExtractionObserver {
    /// Called with each event.
    public var onEvent: ((RarExtractionEvent) -> Void)?

    /// An observer calling `onEvent` (`nil`: none).
    public init(onEvent: ((RarExtractionEvent) -> Void)? = nil) {
        self.onEvent = onEvent
    }
}

/// Settings for ``RarArchive/extract(into:options:observer:)``.
public struct RarExtractionOptions: Sendable {
    /// Creates options with the defaults below.
    public init(resources: SystemResources = .current) {
        self.resources = resources
        disk = ExtractionSettings(resources: resources)
        decodingMemory = resources.decodedChunkMemory
        decoderMemory = resources.dictionaryMemory
    }

    /// The machine ``maxDecoders`` is chosen for when it's `nil`; the defaults of ``disk``, ``decodingMemory``, and
    /// ``decoderMemory`` are for the one the options were made with.
    public var resources: SystemResources

    /// Disk's settings: the writers (``ExtractionSettings/writers``: the most files written at once; Disk's machine
    /// default), the file-system width (at most the writers), stopping at the first failure (on by default: throw it)
    /// or recording failures and going on, duplicates (an entry that's the same item as an earlier one on the
    /// destination's volume; the default, `.keepLast`, is `unrar x -o+`'s), progress (entries and bytes counted as
    /// they're written, for a client to poll, its totals set from the headers first), and timings.
    public var disk: ExtractionSettings
    /// What to do when an item already exists at an entry's path: Disk's policy (fail, replace, skip). Items an earlier
    /// entry made are ``disk``'s `duplicates` to decide.
    public var existingItems = ExistingItemPolicy.fail
    /// Apply the archive's times (modification; creation and access when stored) to files and directories.
    public var restoresTimestamps = true
    /// Apply the archive's times to symbolic links themselves, as `unar` does.
    public var restoresLinkTimestamps = true
    /// Apply a Unix archive's modes (less the umask), as unrar does, and as Native7z and NativeZipArchive apply
    /// theirs. Off: files 0666 and directories 0777 less the umask whatever the archive says (executable bits
    /// included), as `unar` leaves RAR entries. A Windows archive's entries get those either way.
    public var appliesUnixModes = true
    /// With ``appliesUnixModes``, keep setuid, setgid, and sticky bits (stripped by default).
    public var keepsSpecialBits = false
    /// Restore owners and groups (as unrar's `-ow`: a stored name that exists here, else the stored ID). Only as root,
    /// as Disk restores owners; otherwise ignored.
    public var restoresOwnership = false
    /// The password for encrypted data, instead of the one the archive was opened with.
    public var password: String?
    /// The entries to extract, by ``RarEntry/index`` (`nil`: every entry). Others aren't checked (a missing password
    /// or an unsupported method of theirs fails nothing), planned, or announced; streams with no selected or source
    /// entry aren't decoded, and a solid stream is decoded only up to its last one. `sources` are the files selected
    /// hard links and copies need whose targets aren't selected (``RarArchive/linkSources(of:)``): each is written
    /// under a hidden name and the links and copies made from it. Folders above a selected entry are made with default
    /// metadata.
    public var subset: EntrySubset?
    /// Whether every entry is read: the readers then ask for each volume ahead of them as one file.
    var readsWhole: Bool { subset == nil }
    /// The most streams (solid streams and large files) decoded at once by the stream workers. `nil`: every core, fewer
    /// writing to a slow disk (`SystemResources.archiveDecoders(into:)`).
    public var maxDecoders: Int?
    /// ``maxDecoders``, or the machine's.
    func decoders(into output: DecodedOutput) -> Int { decoders(into: output, items: 1, memory: 0) }
    /// ``maxDecoders``, or the machine's for `items` streams whose windows take `memory` bytes of ``decoderMemory`` in all.
    func decoders(into output: DecodedOutput, items: Int, memory: Int) -> Int {
        max(1, maxDecoders ?? resources.archiveDecoders(into: output, each: memory / max(1, items), within: decoderMemory))
    }

    /// The most memory the stream workers' chunks take (decoded data waiting for its writers). Default: the machine's
    /// `SystemResources.decodedChunkMemory` (768 MiB on an M3 Ultra, 256 MiB on an M1). Under 8 MiB (two chunks), the
    /// chunks are made smaller to fit, down to 8 KiB in all.
    public var decodingMemory: Int
    /// The most memory the decoders' windows take at once (a stream's share: its dictionary, as far as its data reaches
    /// into it). Streams wait for their share in archive order; one needing more than all of it is decoded alone.
    /// Default: the machine's `SystemResources.dictionaryMemory` (1 GiB on an M3 Ultra, 512 MiB with 8 GB of memory).
    ///
    /// Outside it: a compressed file of 8 MiB or less that's alone in its stream is decoded by its writer (one at a time
    /// per writer, ``disk``'s `writers`), whose decoder touches no more than the file, its last write-outs, and the
    /// decoder's own buffers: under 26 MiB per writer, whatever its dictionary. (Files of unknown size decoded by
    /// writers take their whole window from a budget of this size of their own.)
    public var decoderMemory: Int
    /// The largest dictionary (decoding window) a file may need: one past it fails with
    /// ``RarError/dictionaryTooLarge(_:_:)`` before anything is allocated. Default 4 GiB, unrar's default limit (it
    /// asks beyond it; RAR7 archives may need up to 64 GiB).
    public var maximumDictionarySize: UInt64 = 4 << 30
    /// The stream workers' chunks: the unit decoded data is handed to the writers in. (For tests: many chunks from
    /// small archives.)
    package var chunkSize = 4 << 20
    /// Files alone in their stream at most this large are decoded by their writer. (For tests: 0 sends every
    /// compressed file through the stream workers.)
    package var writerDecodedLimit = RarContentSource.writerBufferSize
    /// Whether verification claims small consecutive streams together (`RarVerifier.batches`). (For tests: `false`
    /// claims each stream alone, each with its own budget ticket.)
    package var batchesStreams = true
    /// Whether verification's RAR 1.5–4.x decoders may make the PPMd model each stream's first block states (peeked).
    /// (For tests: `false` allows none, as for a stream that starts with LZ and switches to PPMd later, so every PPMd
    /// stream takes the path of one: verified again after the others.)
    package var budgetsPeekedModel = true
    /// Called by a writer before it writes a file, with the entry's index (for tests).
    package var beforeWrite: (@Sendable (_ entry: Int) async -> Void)?
    /// Counts what's decoded and held (for tests).
    package var probe: ExtractionProbe?
    /// Called by verification after each buffer it checks (for tests: cancelling mid-run).
    package var afterBuffer: (@Sendable () -> Void)?
}

/// An entry that failed to extract, and why.
public struct RarExtractionFailure: Error, Sendable, CustomStringConvertible {
    /// The entry that failed.
    public let entry: RarEntry
    /// Where it was to be written, relative to the destination.
    public let path: FilePath
    /// Why.
    public let error: RarError

    /// `path: error`.
    public var description: String { "\(path): \(error)" }
}

/// Something wrong with an entry that doesn't fail it by itself, as unrar warns and reads on: a split file's part whose
/// packed checksum doesn't match (``RarError/packedChecksumMismatch(_:volume:)``; the file's own checksum decides
/// whether it's right).
public struct RarWarning: Sendable, CustomStringConvertible {
    /// The entry.
    public let entry: RarEntry
    /// What's wrong.
    public let issue: RarError

    /// `path: issue`.
    public var description: String { "\(entry.path): \(issue)" }
}

/// What verification found: the entries that failed, and the warnings (entries that may still have verified).
public struct RarVerification: Sendable {
    /// Every failure, in archive order (empty if the archive is intact).
    public var failures: [RarExtractionFailure]
    /// Every warning, in archive order.
    public var warnings: [RarWarning]
}

/// What an extraction did: every failure, the entries skipped, and Disk's report.
public struct RarSummary: Sendable {
    /// Every failure, in archive order (empty if everything was extracted).
    public var failures: [RarExtractionFailure]
    /// The entries not extracted, and why, in archive order.
    public var skipped: [RarSkippedEntry]
    /// What's wrong with entries without failing them (``RarWarning``), in archive order.
    public var warnings: [RarWarning]
    /// Disk's report of the extraction.
    public var report: ExtractionReport<RarError>

    /// A summary of `failures`, `skipped`, `warnings`, and Disk's `report`.
    public init(
        failures: [RarExtractionFailure] = [], skipped: [RarSkippedEntry] = [], warnings: [RarWarning] = [],
        report: ExtractionReport<RarError> = .init()
    ) {
        self.failures = failures
        self.skipped = skipped
        self.warnings = warnings
        self.report = report
    }
}

public extension RarArchive {
    /// Extracts every entry into `destination`, a directory the caller opened (a staging directory an app publishes),
    /// with this archive's policies on a duplicate of its descriptor (`Destination.reopened(with:)`). Everything
    /// extracted gets the destination's quarantine.
    ///
    /// Stored files are written from the mapped volumes; a small compressed file is decoded by its writer; solid
    /// streams and large files by a pool of stream workers, each stream by one worker (a solid stream can't be split),
    /// the writers writing each file as its bytes arrive. Directories are made as planned, files written in parallel,
    /// links made after the files, directories' metadata last.
    ///
    /// As unrar extracts: older versions of files are skipped, symbolic links whose targets leave the destination are
    /// skipped, hard links are made as hard links and file copies as copies. Modes are the archived Unix mode less the
    /// umask; a Windows archive's files get 0666 and directories 0777 less the umask (as `unar` leaves them).
    ///
    /// - Throws: The first failure, with ``RarExtractionOptions/disk``'s `stopsOnFirstFailure` (files extracted before
    ///   it stay; a file that failed is removed); ``RarError/cancelled`` if the task is cancelled; ``RarError/disk(_:)``
    ///   if the destination can't be used.
    @concurrent @discardableResult
    func extract(
        into destination: Destination, options: RarExtractionOptions = .init(), observer: RarExtractionObserver = .init()
    ) async throws(RarError) -> RarSummary {
        let target = try rethrowing(as: RarError.init) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        }
        return try await RarExtractor.extract(storage.with(password: options.password), into: target, options: options, observer: observer)
    }

    /// Extracts every entry beneath `path`, made if needed (a relative path is resolved against the current
    /// directory). Nothing extracted gets a quarantine.
    @concurrent @discardableResult
    func extract(
        to path: FilePath, options: RarExtractionOptions = .init(), observer: RarExtractionObserver = .init()
    ) async throws(RarError) -> RarSummary {
        let target = try rethrowing(as: RarError.init) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
        }
        return try await RarExtractor.extract(storage.with(password: options.password), into: target, options: options, observer: observer)
    }

    /// Decodes every file and checks its checksum, writing nothing (`unrar t`): the failures (empty if the archive is
    /// intact). Streams are verified in parallel, each by one task.
    ///
    /// Cancellation isn't a failure of the entries being checked: they aren't listed, and the call throws instead.
    ///
    /// - Throws: ``RarError/cancelled`` if the task is cancelled before the call returns (a partial list of failures
    ///   would read as an archive that's intact past them).
    @concurrent
    func verify(password: String? = nil) async throws(RarError) -> [RarExtractionFailure] {
        var options = RarExtractionOptions()
        options.password = password
        return try await verify(options: options)
    }

    /// ``verify(password:)`` with extraction's options: the password, the decoders (`maxDecoders`), and their memory
    /// (`decoderMemory`); the rest is extraction's own.
    ///
    /// - Throws: As ``verify(password:)``.
    @concurrent
    func verify(options: RarExtractionOptions) async throws(RarError) -> [RarExtractionFailure] {
        try await verification(options: options).failures
    }

    /// ``verify(password:)``'s failures, and the warnings: split files' parts whose packed checksums don't match
    /// (``RarWarning``), which fail nothing by themselves.
    ///
    /// - Throws: As ``verify(password:)``.
    @concurrent
    func verification(password: String? = nil) async throws(RarError) -> RarVerification {
        var options = RarExtractionOptions()
        options.password = password
        return try await verification(options: options)
    }

    /// ``verification(password:)`` with extraction's options.
    @concurrent
    package func verification(options: RarExtractionOptions) async throws(RarError) -> RarVerification {
        let storage = storage.with(password: options.password)
        let packedChecks = PackedChecksumLog()
        let failures = try await RarVerifier.verify(storage, options: options, packedChecks: packedChecks)
        return RarVerification(failures: failures, warnings: packedChecks.warnings(storage))
    }

    /// RAR's policies for a destination, with `quarantine` on everything extracted.
    internal static func destinationOptions(_ options: RarExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        // The archived mode (or 0666/0777) less the process's umask, as unrar sets it: Disk applies the umask.
        destination.permissions = .umask
        destination.keepsSpecialBits = options.keepsSpecialBits
        destination.restoresOwnership = options.restoresOwnership
        destination.quarantine = quarantine
        // Links whose targets leave the destination are skipped by planning (unrar's rules); Disk refuses the rest
        // (through other links).
        destination.symbolicLinks = .withinDestination
        return destination
    }
}

/// How each entry's data is extracted.
enum EntryPlan {
    /// No data (a directory, a link, an empty file).
    case none
    /// Stored: written from the mapping.
    case stored
    /// Decoded by its writer.
    case decoded
    /// Decoded by a stream worker into the table; the entry's index among its files.
    case streamed(StreamTable, Int32)
    /// Can't be decoded: the entry fails with this.
    case failed(RarError)
}

/// Decides how each entry is extracted, and makes the streams' tables.
struct ExtractionLayout {
    var plans: [EntryPlan]
    var tables: [StreamTable] = []
    /// The stream workers' chunks: a segment per stream, in stream order.
    var pool: AsyncSegmentBufferPool?
    /// The stream workers.
    var decoders = 1
    /// The decoder memory the stream workers' windows take at once (``RarExtractionOptions/decoderMemory``), granted
    /// to streams in their order (a ticket per stream: its segment), as the pool's reservations go.
    var budget: AsyncOrderedByteBudget?

    init(_ archive: ArchiveStorage, options: RarExtractionOptions) {
        let catalog = archive.catalog
        // The pool holds at least two chunks (one decoded while one's written): smaller ones when `decodingMemory` is
        // under two of the usual size, so the pool stays within it (down to 4 KiB chunks).
        let chunkSize = max(min(options.chunkSize, options.decodingMemory / 2), 1 << 12)
        plans = [EntryPlan](repeating: .none, count: catalog.count)
        // Each stream's files, in order (stored files and links are streams of their own: planned here, then skipped).
        let groups = StreamGroups(archive)
        for stream in 0..<groups.count {
            let index = groups.files(stream).first!
            // Not extracted (``RarExtractionOptions/subset``): not checked.
            if let subset = options.subset, !subset.isNeeded(index) { continue }
            let data = catalog.data(index)
            // A redirection of a type unrar doesn't know: its data isn't extracted (nor part of a stream).
            if data.isRedirection {
                plans[index] = .failed(Self.unknownRedirection(catalog, index))
                continue
            }
            if data.isStored {
                // An encrypted one is decrypted by its writer's reader.
                plans[index] = !data.isEncrypted ? .stored : archive.failure(of: index).map { .failed($0) } ?? .decoded
                continue
            }
        }
        var pending: [(files: [Int], sizes: [Int])] = []
        for stream in 0..<groups.count {
            var files = groups.files(stream)
            // Whether the whole stream is one file (a subset's cut doesn't change the full extraction's rules).
            let alone = files.count == 1
            guard let head = files.first, !catalog.data(head).isRedirection, !catalog.data(head).isStored else { continue }
            // With a subset: decoded up to its last selected or source file, not at all without one. The files before
            // it that aren't extracted are decoded into nothing (released below).
            if let subset = options.subset {
                guard let last = files.lastIndex(where: { subset.isNeeded($0) }) else { continue }
                files = files[...last]
            }
            // The files that can be decoded: those before the first that can't (the stream breaks there).
            var decodable = 0
            var broken: (index: Int, error: RarError)?
            for index in files {
                if let error = Self.failure(archive, index, options: options, alone: alone) {
                    broken = (index, error)
                    break
                }
                decodable += 1
            }
            if let broken {
                // The file that breaks the stream fails with its own reason, the later ones because of it (as
                // verification reports them).
                let following = archive.failure(after: broken.index, broken.error)
                for index in files.dropFirst(decodable) {
                    plans[index] = .failed(index == broken.index ? broken.error.named(catalog.path(index)) : following)
                }
            }
            // Older versions at the end aren't decoded at all.
            while decodable > 0, catalog.version(files[files.startIndex + decodable - 1]) != nil {
                plans[files[files.startIndex + decodable - 1]] = .none
                decodable -= 1
            }
            guard decodable > 0 else { continue }
            if decodable == 1, catalog.size(head).map({ $0 <= UInt64(options.writerDecodedLimit) }) ?? true {
                plans[head] = .decoded
                continue
            }
            let used = Array(files.prefix(decodable))
            let sizes = used.map { Int(clamping: catalog.size($0) ?? 0) }
            var total = 0
            var overflow = false
            for size in sizes {
                (total, overflow) = total.addingReportingOverflow(size)
                if overflow { break }
            }
            // The table's memory is its files' (chunk boundaries are arithmetic): only a total past `Int.max` is refused.
            guard !overflow else {
                for index in used {
                    plans[index] = .failed(.unsupportedFeature("a solid stream of more than 2^63 bytes"))
                }
                continue
            }
            pending.append((used, sizes))
        }
        guard !pending.isEmpty else { return }
        decoders = options.decoders(into: .files)
        let capacity = max(options.decodingMemory / chunkSize, 2)
        // A segment for each stream, and a spare for each RAR 1.5–4.x stream: its second pass, if it defers (segments
        // past the streams', reserved in order after them; spares not used are never waited for).
        let deferrable = pending.count(where: { archive.catalog.data($0.files[0]).rar4Version != nil })
        let pool = AsyncSegmentBufferPool(
            segments: pending.count + deferrable, bufferSize: chunkSize, capacity: capacity, maximumReservation: max(2, min(StreamTable.maximumLiveChunks, capacity / decoders))
        )
        self.pool = pool
        budget = AsyncOrderedByteBudget(capacity: options.decoderMemory)
        for (segment, stream) in pending.enumerated() {
            // A RAR 1.5–4.x stream's decoder makes no larger PPMd model than its first block's, which its share
            // includes (none with `budgetsPeekedModel` off, for tests); one asking for more is taken from the budget
            // if it's free (`StreamWorkers.raise`).
            let first = stream.files[0]
            let peeked = archive.ppmdModel(first)
            let model = options.budgetsPeekedModel ? peeked : 0
            let table = StreamTable(
                segment: segment, files: stream.files, sizes: stream.sizes, chunkSize: chunkSize,
                window: Self.window(archive, files: stream.files) - peeked + model, ppmdModel: model,
                rar4: archive.catalog.data(first).rar4Version != nil, deferrable: archive.catalog.data(first).rar4Version != nil,
                pool: pool, probe: options.probe
            )
            options.probe?.tables(table.footprint)
            tables.append(table)
            for (local, index) in stream.files.enumerated() {
                plans[index] = .streamed(table, Int32(local))
                // Not extracted: no writer will need its chunks.
                if let subset = options.subset, !subset.isNeeded(index) { table.releaseAll(file: local) }
            }
        }
        decoders = options.decoders(into: .files, items: tables.count, memory: tables.reduce(0) { $0 + $1.window })
    }

    /// A file whose redirection record has a type past 5 (a file copy): unrar reports "Unknown extra field" and extracts
    /// nothing for it.
    static func unknownRedirection(_ catalog: Catalog, _ index: Int) -> RarError {
        let type = catalog.records[index].redirection
        return .unsupportedFeature("a redirection of unknown type \(type == .max ? "255 or more" : "\(type)")")
    }

    /// Why `index` can't be decoded before anything is: an unknown redirection, encryption, an unsupported compression,
    /// a dictionary over the limit, an unknown size in a stream of several files.
    static func failure(_ archive: ArchiveStorage, _ index: Int, options: RarExtractionOptions, alone: Bool) -> RarError? {
        let catalog = archive.catalog
        let record = catalog.records[index]
        if record.redirection != 0 { return unknownRedirection(catalog, index) }
        if let error = archive.encryptionFailure(index, named: "") { return error }
        let dictionary = Catalog.dictionary(record)
        if let unsupported = dictionary.unsupported { return .unsupportedMethod(unsupported, "") }
        if dictionary.size > options.maximumDictionarySize { return .dictionaryTooLarge("", dictionary.size) }
        if catalog.size(record) == nil, !alone { return .unsupportedFeature("a file of unknown size in a solid stream") }
        return nil
    }

    /// How far past its size the decoder can take one file: to its next write-out (4 MiB, `maximumWrite`), and a
    /// filtered block past that written whole (4 MiB): unrar's write points. The window keeps what it decoded: a solid
    /// stream's next file starts there.
    static let overrunPerFile = 8 << 20

    /// The decoder's own memory past its window: its filter memory (two 4 MiB blocks, `RAR5Decoder.applyFilter`), its
    /// tables and staging.
    static let decoderOverhead = 9 << 20

    /// The decoder memory a stream of `files` takes: its window as far as the stream's output reaches into it (the
    /// window is touched as it's filled: the files' sizes, and each file's overrun past its size, ``overrunPerFile``,
    /// which data that decodes more than its header says builds up across a solid stream's files), at most the whole
    /// window, plus ``decoderOverhead``. A file of unknown size may fill the whole window. A RAR 2.9 stream that starts
    /// with a PPMd block adds the model its first file asks for (`RAR4Decoder.ppmdMemory`; the solid files after it
    /// reuse that model).
    static func window(_ archive: ArchiveStorage, files: some Sequence<Int>) -> Int {
        // The catalog read in place (a local copy retains the arrays every worker shares: `DataReader.start`).
        var model: Int?
        var dictionary = 0
        var reach = 0
        var unknown = false
        for index in files {
            if model == nil { model = archive.ppmdModel(index) }
            dictionary = max(dictionary, max(archive.catalog.data(index).dictionarySize, 1 << 18))
            if let size = archive.catalog.size(index) {
                reach = reach.addingSaturating(Int(clamping: size)).addingSaturating(overrunPerFile)
            } else {
                unknown = true
            }
        }
        return (unknown ? dictionary : min(dictionary, reach)) + decoderOverhead + (model ?? 0)
    }
}

/// The stream workers: each takes the next stream, reserves its buffers and its decoder memory, decodes its files chunk
/// by chunk.
enum StreamWorkers {
    /// A worker keeps its decoder (its window) across streams only while it's this small: a larger one is made again
    /// for each stream, so the memory it held goes back with its budget. (Compared with a share less
    /// ``ExtractionLayout/decoderOverhead``: the window's part.)
    static let keptWindow = 8 << 20

    /// Decodes every table's stream on up to `count` workers, each claiming the next stream in order (they keep claiming
    /// after cancellation, failing each stream's waiters: writers wait in waits cancellation can't reach).
    @concurrent
    static func run(
        _ archive: ArchiveStorage, tables: [StreamTable], pool: AsyncSegmentBufferPool, budget: AsyncOrderedByteBudget, count: Int,
        maximumDictionarySize: UInt64, probe: ExtractionProbe?, packedChecks: PackedChecksumLog, readsWhole: Bool
    ) async {
        await forEachClaimed(tables.count, workers: count) {
            DataReader(
                archive: archive, maximumDictionarySize: maximumDictionarySize, probe: probe, packedChecks: packedChecks, readsWhole: readsWhole
            )
        } onCancel: {
            pool.close()
            budget.close()
        } _: { @concurrent index, reader in
            await decode(tables[index], reader: &reader, pool: pool, budget: budget)
        }
    }

    /// Decodes one stream's files into its chunks. Every return before the stream asks the budget passes its ticket
    /// (later streams wait for it); a closed budget needs none.
    private nonisolated(nonsending) static func decode(
        _ table: StreamTable, reader: inout DataReader, pool: AsyncSegmentBufferPool, budget: AsyncOrderedByteBudget
    ) async {
        let chunkCount = table.chunkCount
        // Its turn for buffers and for decoder memory, even when no file needs it any more: later streams wait for both.
        let abandoned = table.isAbandoned
        guard await pool.reserve(table.segment, count: abandoned ? 0 : min(chunkCount, pool.maximumReservation)) else {
            budget.pass(table.segment)
            table.fail(from: 0, .cancelled)
            return
        }
        defer { pool.finish(table.segment) }
        if abandoned || table.isAbandoned {
            budget.pass(table.segment)
            table.fail(from: 0, .cancelled)
            return
        }
        guard await budget.acquire(table.segment, bytes: table.window) else {
            table.fail(from: 0, .cancelled)
            return
        }
        // A larger PPMd model than the share's, taken from the budget mid-stream (`raise`).
        var extra = 0
        defer {
            budget.release(table.window + extra)
            // The window (and model) this stream made goes with its budget.
            if table.window + extra - ExtractionLayout.decoderOverhead > keptWindow { reader.releaseMemory() }
        }
        if table.rar4 { reader.limitPPMd(to: table.ppmdModel) }
        let files = table.files.count
        var file = 0
        var failure = start(table, 0, reader: &reader)
        // Where the stream's output has reached.
        var position = 0
        var chunk = 0
        var done = false
        while chunk < chunkCount, !done {
            // Every file done (written, skipped, failed, or dropped by Disk): the rest isn't decoded.
            guard !Task.isCancelled, !table.isAbandoned, let buffer = await pool.acquire(table.segment) else {
                table.fail(from: chunk, .cancelled)
                return
            }
            let chunkEnd = table.chunkStart(chunk + 1)
            let chunkStart = table.chunkStart(chunk)
            // Pool buffers are never given back (`giveBack`), so they need no `reuse` (a `madvise` per chunk) either.
            let storage = pool.storage(buffer)
            while failure == nil {
                let fileEnd = table.fileStarts[file + 1]
                if position < fileEnd {
                    // The file's next bytes: this chunk's part of its place.
                    if position >= chunkEnd { break }
                    let end = min(chunkEnd, fileEnd)
                    // Unsafe: an output span over the chunk's buffer. Safe: the worker owns the buffer until it publishes
                    // it (it isn't in the table yet, so no writer reads it).
                    let (error, produced) = unsafe storage.withOutputRawSpan(overwriting: (position - chunkStart)..<(end - chunkStart)) {
                        output -> (RarError?, Int) in
                        do throws(RarError) {
                            while output.freeCapacity > 0, try reader.read(into: &output) {}
                        } catch {
                            return (error, output.byteCount)
                        }
                        return (nil, output.byteCount)
                    }
                    if let error {
                        // A PPMd model past the share, the rest free: decoded again to here, then on from here.
                        if raise(table, &reader, error, budget: budget, extra: &extra) {
                            failure = replay(table, &reader, file: file, to: position, drained: false, storage: storage, chunkStart: chunkStart)
                            if let failure { table.streamFailed(from: file, failure) }
                            continue
                        }
                        // The model can't be taken now: this file and every later one go to the second pass. Or the
                        // stream's window is lost: they fail. Either way before the chunk is published, so their
                        // writers write none of it.
                        failure = error
                        if Self.defers(table, reader, error) { table.deferStream(from: file) } else { table.streamFailed(from: file, error) }
                    } else if produced < end - position {
                        // The file's data ended before its size: its writer writes what there is (as unrar does: the
                        // checksum, not the size, says whether it's right). The rest of its place is never read.
                        table.fileEnded(file, produced: reader.produced)
                        position = fileEnd
                    } else {
                        position = end
                    }
                    continue
                }
                // The file's place is full (or its data ended): the rest of its data is decoded and dropped, as unrar
                // decodes it (up to its first write-out past the size), so the next file continues where unrar's does.
                // An empty file's data is decoded here too.
                do throws(RarError) {
                    try reader.drain()
                } catch {
                    // As above, the file's data wholly read and drained again.
                    if raise(table, &reader, error, budget: budget, extra: &extra) {
                        failure = replay(table, &reader, file: file, to: table.fileStarts[file + 1], drained: true, storage: storage, chunkStart: chunkStart)
                        if let failure { table.streamFailed(from: file, failure) }
                    } else {
                        // Not taken: the file (its data written, its overrun not known) goes to the second pass with
                        // the rest, or fails.
                        failure = error
                        if Self.defers(table, reader, error) { table.deferStream(from: file) } else { table.streamFailed(from: file, error) }
                    }
                    if failure != nil { break }
                }
                // What it decoded past the file's size, for its writer's checksum (before the chunk is published).
                if reader.overrun.count > 0 { table.fileOverran(file, reader.overrun) }
                if file + 1 == files {
                    done = true
                    break
                }
                file += 1
                failure = start(table, file, reader: &reader)
            }
            table.publish(chunk, buffer: buffer)
            if let failure {
                table.fail(from: chunk + 1, failure)
                return
            }
            if done { break }
            // The next chunk with data: those wholly in a short file's missing part are skipped (no buffer, no writer
            // reads them: the file's writer stops where its data ends).
            let next = table.chunk(containing: position)
            if next > chunk + 1 { table.skip(to: next) }
            chunk = max(chunk + 1, next)
        }
    }

    /// After `limitExceeded` from a RAR 1.5–4.x PPMd block asking for a larger model than the stream holds: takes the
    /// difference from the budget if it's free now (`tryAcquire`, which never waits, so no wait joins a cycle: the
    /// stream ends without waiting on the budget and gives it back), and raises the reader's limit to the model asked
    /// for. `false`: not taken, and the stream fails `limitExceeded` as before (round 2 defers it instead).
    private static func raise(
        _ table: StreamTable, _ reader: inout DataReader, _ error: RarError, budget: AsyncOrderedByteBudget, extra: inout Int
    ) -> Bool {
        guard table.rar4, error.isLimitExceeded else { return false }
        let requested = reader.requestedPPMdMemory
        let held = table.ppmdModel + extra
        guard requested > held else { return false }
        // Geometrically (twice what's held, at most the largest model), so a stream whose resets ask a little more each
        // time is decoded again a few times (8 at most from 1 MiB), not once per reset; what's asked for if that isn't free.
        let doubled = min(max(requested, held &* 2), DataReader.maximumPPMdModel)
        let taken: Int
        if doubled > requested, budget.tryAcquire(bytes: doubled - held) {
            taken = doubled
        } else if budget.tryAcquire(bytes: requested - held) {
            taken = requested
        } else {
            return false
        }
        extra += taken - held
        reader.limitPPMd(to: taken)
        return true
    }

    /// Whether `limitExceeded` defers the rest of a first pass's stream to the second pass: a RAR 1.5–4.x PPMd block
    /// asked for a model the share doesn't hold and the budget couldn't give now, no larger than the largest a stream
    /// may make (`DataReader.maximumPPMdModel`: the second pass's limit, so it can't defer again).
    private static func defers(_ table: StreamTable, _ reader: borrowing DataReader, _ error: RarError) -> Bool {
        guard table.deferrable, table.rar4, error.isLimitExceeded else { return false }
        let requested = reader.requestedPPMdMemory
        return requested > 0 && requested <= DataReader.maximumPPMdModel
    }

    /// Decodes the stream again from its start (its limit raised) to stream offset `end` in file `current` (its data
    /// wholly, and drained, if `drained`), dropping the bytes: what was delivered. The bytes still in the current chunk
    /// (from `chunkStart`, not yet published) are compared with these; those published before are covered by their
    /// files' checksums (a file across the point is checked over the first decode's bytes and the second's). Returns
    /// the failure, or `nil`. Runs only after `raise`, at most once per larger model (a few times: `raise` doubles it).
    ///
    /// The bytes count in the probe apart (`replayedBytes`). Reading from the start again moves the volumes'
    /// read-ahead (`MappedFile.ReadAhead`) back: advice only, so it costs time on a cold volume, never correctness; not
    /// worth undoing for a path this rare.
    private static func replay(
        _ table: StreamTable, _ reader: inout DataReader, file current: Int, to end: Int, drained: Bool, storage: RawStorage,
        chunkStart: Int
    ) -> RarError? {
        reader.replaying = true
        defer { reader.replaying = false }
        do throws(RarError) {
            try withUnsafeTemporaryAllocation(byteCount: 1 << 16, alignment: 16) { (scratch: UnsafeMutableRawBufferPointer) throws(RarError) in
                for file in 0...current {
                    try reader.start(table.files[file], continuing: file > 0)
                    var at = table.fileStarts[file]
                    let target = file < current ? table.fileStarts[file + 1] : end
                    while at < target {
                        // Unsafe: the temporary buffer, cut to the bytes still to decode (the reader stops exactly at
                        // `target`). Safe: it lives for this closure, and only these bytes are written to it.
                        let room = unsafe UnsafeMutableRawBufferPointer(rebasing: scratch[0..<min(scratch.count, target - at)])
                        var space = unsafe OutputRawSpan(buffer: room, initializedCount: 0)
                        var more = true
                        while space.freeCapacity > 0, more {
                            more = try reader.read(into: &space)
                        }
                        // Unsafe: the bytes just decoded. Safe: `finalize` says how many the span initialized.
                        let produced = unsafe space.finalize(for: room)
                        // The part of them still in the chunk's buffer, compared.
                        let from = max(at, chunkStart)
                        if from < at + produced {
                            let earlier = storage.bytes((from - chunkStart)..<(at + produced - chunkStart))
                            // Unsafe: reading the decoded bytes. Safe: `from - at + offset` is below `produced`.
                            for offset in 0..<earlier.byteCount
                                where unsafe room[from - at + offset] != earlier.unsafeLoad(fromByteOffset: offset, as: UInt8.self) {
                                throw .decoding(.invalidValue, "")
                            }
                        }
                        at += produced
                        if produced == 0 || !more { break }
                    }
                    if file < current || drained { try reader.drain() }
                }
            }
            return nil
        } catch {
            return error
        }
    }

    /// Starts file `file` of the table (the stream's first afresh, the others continuing it): its failure, or `nil`.
    private static func start(_ table: StreamTable, _ file: Int, reader: inout DataReader) -> RarError? {
        do throws(RarError) {
            try reader.start(table.files[file], continuing: file > 0)
            return nil
        } catch {
            // The stream can't go on: this file and every later one fail.
            table.streamFailed(from: file, error)
            return error
        }
    }
}

package extension RarArchive {
    /// The bytes the process's malloc zones gained while this archive's extraction layout was made (its stream tables,
    /// chunk pool, and decoder budget), measured with the layout alive: the fewest of `tries` (other threads'
    /// allocations only add). For tests: what an extraction holds for its streams, whatever their files claim.
    func layoutAllocation(options: RarExtractionOptions, tries: Int = 3) -> Int {
        var fewest = Int.max
        for _ in 0..<max(1, tries) {
            let before = HeapUsage.bytesInUse
            let layout = ExtractionLayout(storage, options: options)
            fewest = min(fewest, HeapUsage.bytesInUse - before)
            withExtendedLifetime(layout) {}
        }
        return fewest
    }
}
