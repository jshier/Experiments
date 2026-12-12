internal import Bytes
internal import BytesAsync
internal import Darwin
public import Disk
internal import Foundation
public import System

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
    public init() {}

    /// Disk's settings: the writers (``ExtractionSettings/writers``: the most files written at once; Disk's machine
    /// default), the file-system width (at most the writers), stopping at the first failure (on by default: throw it)
    /// or recording failures and going on, duplicates (an entry that's the same item as an earlier one on the
    /// destination's volume; the default, `.keepLast`, is `unrar x -o+`'s), progress (entries and bytes counted as
    /// they're written, for a client to poll, its totals set from the headers first), and timings.
    public var disk = ExtractionSettings()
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
    /// The most streams (solid streams and large files) decoded at once by the stream workers. `nil`: Disk's default
    /// writers (`DiskDefaults.writers`).
    public var maxDecoders: Int?
    /// The most memory the stream workers' chunks take (decoded data waiting for its writers). Default 768 MiB. Under 8
    /// MiB (two chunks), the chunks are made smaller to fit, down to 8 KiB in all.
    public var decodingMemory = 768 << 20
    /// The most memory the decoders' windows take at once (a stream's share: its dictionary, as far as its data reaches
    /// into it). Streams wait for their share in archive order; one needing more than all of it is decoded alone.
    /// Default 1 GiB.
    ///
    /// Outside it: a compressed file of 8 MiB or less that's alone in its stream is decoded by its writer (one at a time
    /// per writer, ``disk``'s `writers`), whose decoder touches no more than the file, its last write-outs, and the
    /// decoder's own buffers: under 26 MiB per writer, whatever its dictionary. (Files of unknown size decoded by
    /// writers take their whole window from a budget of this size of their own.)
    public var decoderMemory = 1 << 30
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

/// What an extraction did: every failure, the entries skipped, and Disk's report.
public struct RarSummary: Sendable {
    /// Every failure, in archive order (empty if everything was extracted).
    public var failures: [RarExtractionFailure]
    /// The entries not extracted, and why, in archive order.
    public var skipped: [RarSkippedEntry]
    /// Disk's report of the extraction.
    public var report: ExtractionReport<RarError>

    /// A summary of `failures`, `skipped`, and Disk's `report`.
    public init(failures: [RarExtractionFailure] = [], skipped: [RarSkippedEntry] = [], report: ExtractionReport<RarError> = .init()) {
        self.failures = failures
        self.skipped = skipped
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
        let target: Destination
        do throws(DiskError) {
            target = try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        } catch {
            throw RarError(error)
        }
        return try await RarExtractor.extract(storage.with(password: options.password), into: target, options: options, observer: observer)
    }

    /// Extracts every entry beneath `path`, made if needed (a relative path is resolved against the current
    /// directory). Nothing extracted gets a quarantine.
    @concurrent @discardableResult
    func extract(
        to path: FilePath, options: RarExtractionOptions = .init(), observer: RarExtractionObserver = .init()
    ) async throws(RarError) -> RarSummary {
        let root = (path.isAbsolute ? path : FilePath(FileManager.default.currentDirectoryPath).pushing(path)).lexicallyNormalized()
        let target: Destination
        do throws(DiskError) {
            target = try Destination(root, options: Self.destinationOptions(options, quarantine: nil))
        } catch {
            throw RarError(error)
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

    /// ``verify(password:)`` with extraction's options (the password, the decoders, and their memory).
    @concurrent
    package func verify(options: RarExtractionOptions) async throws(RarError) -> [RarExtractionFailure] {
        try await RarVerifier.verify(storage.with(password: options.password), options: options)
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
            let data = catalog.data(index)
            // A redirection of a type unrar doesn't know: its data isn't extracted (nor part of a stream).
            if data.isRedirection {
                plans[index] = .failed(Self.unknownRedirection(catalog, index))
                continue
            }
            if data.isStored {
                plans[index] = data.isEncrypted ? .failed(archive.failure(of: index)!) : .stored
                continue
            }
        }
        var pending: [(files: [Int], sizes: [Int])] = []
        for stream in 0..<groups.count {
            let files = groups.files(stream)
            guard let head = files.first, !catalog.data(head).isRedirection, !catalog.data(head).isStored else { continue }
            // The files that can be decoded: those before the first that can't (the stream breaks there).
            var decodable = 0
            var broken: RarError?
            for index in files {
                if let error = Self.failure(archive, index, options: options, alone: files.count == 1) {
                    broken = error.named(catalog.path(index))
                    break
                }
                decodable += 1
            }
            for index in files.dropFirst(decodable) {
                let own = Self.failure(archive, index, options: options, alone: files.count == 1)
                plans[index] = .failed(own?.named(catalog.path(index)) ?? broken ?? .cancelled)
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
        let decoders = max(1, options.maxDecoders ?? DiskDefaults.writers)
        let capacity = max(options.decodingMemory / chunkSize, 2)
        let pool = AsyncSegmentBufferPool(
            segments: pending.count, bufferSize: chunkSize, capacity: capacity, maximumReservation: max(2, min(StreamTable.maximumLiveChunks, capacity / decoders))
        )
        self.pool = pool
        budget = AsyncOrderedByteBudget(capacity: options.decoderMemory)
        for (segment, stream) in pending.enumerated() {
            let table = StreamTable(
                segment: segment, files: stream.files, sizes: stream.sizes, chunkSize: chunkSize,
                window: Self.window(archive, files: stream.files), pool: pool, probe: options.probe
            )
            options.probe?.tables(table.footprint)
            tables.append(table)
            for (local, index) in stream.files.enumerated() {
                plans[index] = .streamed(table, Int32(local))
            }
        }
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
        if record.flags.contains(.encrypted) { return Decryption.unavailable("", hasPassword: archive.password != nil) }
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
    /// window, plus ``decoderOverhead``. A file of unknown size may fill the whole window.
    static func window(_ archive: ArchiveStorage, files: some Collection<Int>) -> Int {
        let catalog = archive.catalog
        var dictionary = 0
        var reach = 0
        var unknown = false
        for index in files {
            dictionary = max(dictionary, max(catalog.data(index).dictionarySize, 1 << 18))
            if let size = catalog.size(index) {
                let (sum, overflow) = reach.addingReportingOverflow(Int(clamping: size))
                let (next, overflowAgain) = sum.addingReportingOverflow(overrunPerFile)
                reach = overflow || overflowAgain ? .max : next
            } else {
                unknown = true
            }
        }
        return (unknown ? dictionary : min(dictionary, reach)) + decoderOverhead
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
        maximumDictionarySize: UInt64, probe: ExtractionProbe?
    ) async {
        await forEachClaimed(tables.count, workers: count) {
            DataReader(archive: archive, maximumDictionarySize: maximumDictionarySize, probe: probe)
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
        defer {
            budget.release(table.window)
            // The window this stream made goes with its budget.
            if table.window - ExtractionLayout.decoderOverhead > keptWindow { reader.releaseMemory() }
        }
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
                        // The stream's window is lost: this file and every later one fail (before the chunk is
                        // published, so their writers write none of it).
                        failure = error
                        table.streamFailed(from: file, error)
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
                    // What it decoded past the file's size, for its writer's checksum (before the chunk is published).
                    if reader.overrun.count > 0 { table.fileOverran(file, reader.overrun) }
                } catch {
                    failure = error
                    table.streamFailed(from: file, error)
                    break
                }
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

extension RarArchive {
    /// The bytes the process's malloc zones gained while this archive's extraction layout was made (its stream tables,
    /// chunk pool, and decoder budget), measured with the layout alive: the fewest of `tries` (other threads'
    /// allocations only add). For tests: what an extraction holds for its streams, whatever their files claim.
    package func layoutAllocation(options: RarExtractionOptions, tries: Int = 3) -> Int {
        var fewest = Int.max
        for _ in 0..<max(1, tries) {
            let before = Self.allocatedBytes()
            let layout = ExtractionLayout(storage, options: options)
            fewest = min(fewest, Self.allocatedBytes() - before)
            withExtendedLifetime(layout) {}
        }
        return fewest
    }

    private static func allocatedBytes() -> Int {
        var statistics = malloc_statistics_t()
        // Unsafe: fills a local struct. Safe: `statistics` is valid for the call, which only writes it.
        unsafe malloc_zone_statistics(nil, &statistics)
        return statistics.size_in_use
    }
}
