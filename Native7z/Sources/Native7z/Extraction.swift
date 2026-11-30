internal import Bytes
internal import BytesAsync
public import Disk
import Foundation
public import System

/// Something that happened while planning an extraction, for progress reporting: events arrive in archive order, as
/// each entry is planned, before its file is written.
public enum SevenZipExtractionEvent: Sendable {
    case creatingDirectory(SevenZipEntry, path: FilePath)
    /// A file will be written (files are written in parallel after planning: this precedes the write).
    case extracting(SevenZipEntry, path: FilePath)
    /// A symbolic link will be made (after the files), pointing at `destination`.
    case linking(SevenZipEntry, path: FilePath, destination: String)
    /// The entry isn't extracted: an anti item, or a directory whose name has nothing left once cleaned. (A file or
    /// link with such a name is a failure.)
    case skipped(SevenZipEntry)
    /// The entry's name was absolute or had `..` components, which were removed, or it had none (a file named, as 7-Zip
    /// names it, after the archive less its extension): it's extracted to `path`.
    case pathAdjusted(SevenZipEntry, path: FilePath)
}

/// What planning tells its caller: each entry's event. Called serially, in archive order, on the planning task.
public struct SevenZipExtractionObserver {
    public var onEvent: ((SevenZipExtractionEvent) -> Void)?

    public init(onEvent: ((SevenZipExtractionEvent) -> Void)? = nil) {
        self.onEvent = onEvent
    }
}

/// Settings for ``SevenZipArchive/extract(into:options:observer:)``.
public struct SevenZipExtractionOptions: Sendable {
    /// Creates options with the defaults below.
    public init() {}

    /// What to do when an item already exists at an entry's path: Disk's policy (fail, replace, skip). Items an earlier
    /// entry made are ``duplicates``' to decide.
    public var existingItems = ExistingItemPolicy.fail
    /// What to do with an entry that's the same item as an earlier one on the destination's volume: one path named
    /// twice, or names the volume folds together (case, NFC and NFD). Disk's policy. The default, `.keepLast`, is
    /// `7zz x -y`'s: the later entry wins (without `-y` 7-Zip asks, and an answer of "skip all", `-aos`, is
    /// `.keepFirst`). Archive Utility keeps the first. Unlike 7-Zip, a file never replaces a directory or a directory a
    /// file: the later fails without stopping the extraction (`7zz -y` replaces an empty directory with the file).
    public var duplicates = DuplicatePolicy.keepLast
    /// Apply the archive's times (modification; access and creation when stored) to files and directories.
    public var restoresTimestamps = true
    /// Apply the archive's times to symbolic links themselves, as `7zz x` does.
    public var restoresLinkTimestamps = true
    /// Keep setuid, setgid, and sticky bits from the archive's Unix modes (stripped by default).
    public var keepsSpecialBits = false
    /// The password for encrypted data, instead of the one the archive was opened with.
    public var password: String?
    /// The most files written at once (Disk's writers). `nil`: Disk's machine defaults.
    public var maxConcurrency: Int?
    /// The most folders (and LZMA2 blocks) decoded at once by the folder workers. `nil`: the performance cores.
    public var maxDecoders: Int?
    /// The most memory the folder workers' chunks take (decoded data waiting for its writers). Default 768 MiB.
    public var decodingMemory = 768 << 20
    /// Where entries and bytes are counted as they're written, for a client to poll. Its totals are set from the
    /// header before anything is written.
    public var progress: ExtractionProgress?
    /// Stop at the first entry that fails (and throw it), or record failures and go on.
    public var stopsOnFirstFailure = true
    /// The folder workers' chunks: the unit decoded data is handed to the writers in. (For tests: many chunks from
    /// small archives.)
    package var chunkSize = 4 << 20
    /// LZMA2 blocks are merged into segments of at least this much output (one worker decodes a segment).
    package var minimumSegment = 16 << 20
    /// Called by a writer before it writes a file, with the entry's index (for tests: delaying one entry forces an
    /// order on writers that would otherwise race).
    package var beforeWrite: (@Sendable (_ entry: Int) async -> Void)?
}

/// An entry that failed to extract, and why.
public struct SevenZipExtractionFailure: Error, Sendable, CustomStringConvertible {
    public let entry: SevenZipEntry
    /// Where it was to be written, relative to the destination.
    public let path: FilePath
    public let error: SevenZipError

    public var description: String { "\(path): \(error)" }
}

/// What an extraction did: every failure, and Disk's report (counts, bytes, what the volume couldn't hold, timings).
public struct SevenZipSummary: Sendable {
    /// Every failure, in archive order (empty if everything was extracted).
    public var failures: [SevenZipExtractionFailure]
    /// Disk's report of the extraction: its `duplicatesDropped` counts entries dropped or replaced
    /// (``SevenZipExtractionOptions/duplicates``), and its `topLevelNames` are the archive's names decomposed, as
    /// Archive Utility counts a 7z's to decide between one item and a folder.
    public var report: ExtractionReport<SevenZipError>

    public init(failures: [SevenZipExtractionFailure] = [], report: ExtractionReport<SevenZipError> = .init()) {
        self.failures = failures
        self.report = report
    }
}

public extension SevenZipArchive {
    /// Extracts every entry into `destination`, a directory the caller opened (a staging directory an app publishes),
    /// with this archive's policies on a duplicate of its descriptor (`Destination.reopened(with:)`). Everything
    /// extracted gets the destination's quarantine.
    ///
    /// Folders holding one small file are decoded by the writers; solid folders and large files' folders by a pool of
    /// folder workers, each folder (and each of its LZMA2 blocks) on its own, in parallel, the writers writing each file
    /// as its bytes arrive. Directories are made as planned, files written in parallel, links made after the files,
    /// directories' metadata last.
    ///
    /// - Throws: The first failure, with ``SevenZipExtractionOptions/stopsOnFirstFailure`` (files extracted before it
    ///   stay; a file that failed is removed); ``SevenZipError/cancelled`` if the task is cancelled;
    ///   ``SevenZipError/disk(_:)`` if the destination can't be used.
    @concurrent @discardableResult
    func extract(
        into destination: Destination, options: SevenZipExtractionOptions = .init(), observer: SevenZipExtractionObserver = .init()
    ) async throws(SevenZipError) -> SevenZipSummary {
        let target: Destination
        do throws(DiskError) {
            target = try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
        } catch {
            throw SevenZipError(error)
        }
        return try await SevenZipExtractor.extract(
            storage(for: options), into: target, unnamed: Self.unnamedEntryName(for: path), options: options, observer: observer
        )
    }

    /// Extracts every entry beneath `path`, made if needed (a relative path is resolved against the current
    /// directory). Nothing extracted gets a quarantine: for one, open a `Destination` with it and use the
    /// `Destination` form.
    @concurrent @discardableResult
    func extract(
        to path: FilePath, options: SevenZipExtractionOptions = .init(), observer: SevenZipExtractionObserver = .init()
    ) async throws(SevenZipError) -> SevenZipSummary {
        let root = (path.isAbsolute ? path : FilePath(FileManager.default.currentDirectoryPath).pushing(path)).lexicallyNormalized()
        let target: Destination
        do throws(DiskError) {
            target = try Destination(root, options: Self.destinationOptions(options, quarantine: nil))
        } catch {
            throw SevenZipError(error)
        }
        return try await SevenZipExtractor.extract(
            storage(for: options), into: target, unnamed: Self.unnamedEntryName(for: self.path), options: options, observer: observer
        )
    }

    /// The name 7-Zip gives a file or link the archive names with nothing (`7zz x`): the archive's name less its last
    /// extension, or with a `~` if it has none.
    internal static func unnamedEntryName(for archive: FilePath) -> String {
        let name = archive.lastComponent?.string ?? ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex { return String(name[..<dot]) }
        return name + "~"
    }

    /// Decodes every entry and checks its CRC, writing nothing: the failures (empty if the archive is intact).
    @concurrent
    func verify(password: String? = nil) async -> [SevenZipExtractionFailure] {
        var options = SevenZipExtractionOptions()
        options.password = password
        options.stopsOnFirstFailure = false
        return await SevenZipVerifier.verify(storage(for: options), options: options)
    }

    /// The storage for an extraction: this archive's (with whether its password is verified), or one with the options'
    /// other password.
    internal func storage(for options: SevenZipExtractionOptions) -> ArchiveStorage {
        guard let password = options.password else { return storage }
        let bytes = AESProperties.passwordBytes(password)
        if bytes == storage.password { return storage }
        return ArchiveStorage(
            file: storage.file, database: storage.database, entries: storage.entries, password: bytes, keys: storage.keys,
            headerEncrypted: storage.headerEncrypted
        )
    }

    /// 7z's policies for a destination, with `quarantine` on everything extracted.
    internal static func destinationOptions(_ options: SevenZipExtractionOptions, quarantine: Quarantine?) -> DestinationOptions {
        var destination = DestinationOptions()
        destination.existingItems = options.existingItems
        // The modes planning computes (as `7zz x` leaves them: the archived mode less the umask) set as they are.
        destination.permissions = .exact
        destination.keepsSpecialBits = options.keepsSpecialBits
        destination.quarantine = quarantine
        return destination
    }
}

/// How each folder is extracted.
enum FolderPlan {
    /// A small file alone in its folder: its writer decodes it.
    case decoded
    /// The Copy coder over one pack stream: files written from the mapping. The pack stream's offset in the file.
    case stored(Int)
    /// Decoded by the folder workers into a table the writers read.
    case segmented(FolderTable)
    /// Can't be decoded (an unsupported method, no password): every entry in it fails with this.
    case failed(SevenZipError)
}

/// A run of a folder's data one worker decodes.
struct Segment: Sendable {
    let table: FolderTable
    /// The segment's number in the pool.
    let index: Int
    /// Its chunks in the table.
    let chunks: Range<Int>
    /// For an LZMA2 block: its packed bytes in the file and the dictionary byte. `nil`: the folder's coder graph.
    let block: Range<Int>?
    let dictionaryByte: UInt8
}

/// Decides how each folder is extracted, and cuts the segmented ones into segments.
struct ExtractionLayout {
    var folders: [FolderPlan] = []
    var segments: [Segment] = []
    var pool: ChunkPool?

    /// Folders with one substream at most this large are decoded by their writer (whole, in its buffer).
    static let decodedLimit = SevenZipContentSource.writerBufferSize

    init(_ archive: ArchiveStorage, options: SevenZipExtractionOptions) {
        let database = archive.database
        let chunkSize = max(options.chunkSize, 1 << 12)
        let minimumSegment = options.minimumSegment
        // Which substreams are links (their targets are captured, not written). One too long to be a target is planned
        // as a failure, its chunks used and given back as a file's: nothing is allocated for its claimed size.
        var isLink = [Bool](repeating: false, count: database.substreamSizes.count)
        for entry in archive.entries where entry.kind == .symbolicLink && entry.substream >= 0 && !SevenZipArchive.isOversizedLink(entry) {
            isLink[entry.substream] = true
        }
        struct Pending {
            var folder: Int
            var chunkStarts: [Int]
            var chunkSegments: [Int32]
            var blocks: [(chunks: Range<Int>, block: Range<Int>?, dictionary: UInt8)]
        }
        var pending: [Pending] = []
        var segmentCount = 0
        folders.reserveCapacity(database.folders.count)
        for (index, folder) in database.folders.enumerated() {
            do throws(SevenZipError) {
                try FolderDecoder.check(folder, in: database, hasPassword: archive.password != nil)
            } catch {
                folders.append(.failed(error))
                continue
            }
            let size = folder.unpackSize(in: database)
            let coder = database.coders[folder.coders.lowerBound]
            let stream = folder.firstPackStream
            if folder.coders.count == 1, coder.method == Coder.Method.copy, folder.packedInputs.count == 1,
               database.packOffsets[stream + 1] - database.packOffsets[stream] >= size {
                folders.append(.stored(database.packOffsets[stream]))
                continue
            }
            if folder.substreams.count <= 1, size <= Self.decodedLimit {
                folders.append(.decoded)
                continue
            }
            // The chunk table is a few words a chunk: a million chunks (4 TiB) at most.
            guard size / chunkSize < 1 << 20 else {
                folders.append(.failed(.unsupportedFeature("a folder of \(size) bytes")))
                continue
            }
            // Segmented: LZMA2 alone over one pack stream splits at its dictionary resets.
            var blocks: [(start: Int, unpacked: Int)] = []
            var dictionary: UInt8 = 0
            var packed = 0..<0
            if folder.coders.count == 1, coder.method == Coder.Method.lzma2, folder.packedInputs.count == 1,
               let byte = database.properties[coder.properties].first {
                dictionary = byte
                packed = database.packOffsets[stream]..<database.packOffsets[stream + 1]
                // Unsafe: the mapping's bytes of the pack stream (checked against the file's size with the header).
                // Safe: `archive.file` keeps the mapping alive for the scan, and the span doesn't outlive it.
                let span = unsafe RawSpan(_unsafeBytes: archive.file.buffer(packed))
                blocks = Self.lzma2Blocks(span, size: size) ?? []
            }
            var plan = Pending(folder: index, chunkStarts: [], chunkSegments: [], blocks: [])
            plan.chunkStarts.reserveCapacity(size / chunkSize + 2)
            // Segments: the blocks merged to at least `minimumSegment`, or the whole folder.
            var runs: [(start: Int, end: Int, packedStart: Int, packedEnd: Int)] = []
            if blocks.count >= 2 {
                var runStart = 0
                for next in 1...blocks.count {
                    let end = next < blocks.count ? blocks[next].unpacked : size
                    let packedEnd = next < blocks.count ? blocks[next].start : packed.count
                    if end - blocks[runStart].unpacked >= minimumSegment || next == blocks.count {
                        runs.append((blocks[runStart].unpacked, end, blocks[runStart].start, packedEnd))
                        runStart = next
                    }
                }
            } else {
                runs.append((0, size, 0, 0))
            }
            for run in runs {
                let first = plan.chunkStarts.count
                var offset = run.start
                repeat {
                    plan.chunkStarts.append(offset)
                    plan.chunkSegments.append(Int32(segmentCount))
                    offset += chunkSize
                } while offset < run.end
                let block: Range<Int>? = runs.count > 1 ? (packed.lowerBound + run.packedStart)..<(packed.lowerBound + run.packedEnd) : nil
                plan.blocks.append((first..<plan.chunkStarts.count, block, dictionary))
                segmentCount += 1
            }
            plan.chunkStarts.append(size)
            pending.append(plan)
            folders.append(.decoded) // Replaced below, once the pool exists.
        }
        guard !pending.isEmpty else { return }
        let decoders = max(1, options.maxDecoders ?? DiskDefaults.writers)
        let capacity = max(options.decodingMemory / chunkSize, 2)
        let pool = ChunkPool(
            segments: segmentCount, chunkSize: chunkSize, capacity: capacity,
            maximumReservation: max(2, min(16, capacity / decoders))
        )
        self.pool = pool
        var segmentIndex = 0
        for plan in pending {
            let folder = database.folders[plan.folder]
            var fileStarts = [Int]()
            fileStarts.reserveCapacity(folder.substreams.count + 1)
            var offset = 0
            var links: [Int] = []
            for (local, substream) in folder.substreams.enumerated() {
                fileStarts.append(offset)
                offset += database.substreamSizes[substream]
                if isLink[substream] { links.append(local) }
            }
            fileStarts.append(offset)
            let table = FolderTable(
                folder: plan.folder, isEncrypted: folder.isEncrypted, chunkStarts: plan.chunkStarts, chunkSegments: plan.chunkSegments,
                fileStarts: fileStarts, linkSubstreams: links, pool: pool
            )
            folders[plan.folder] = .segmented(table)
            for block in plan.blocks {
                segments.append(Segment(table: table, index: segmentIndex, chunks: block.chunks, block: block.block, dictionaryByte: block.dictionary))
                segmentIndex += 1
            }
        }
    }

    /// The dictionary resets of a raw LZMA2 stream of `size` bytes of output: where each block starts, packed and
    /// unpacked. `nil` if the stream can't be split there (it doesn't start with a reset, or doesn't add up).
    static func lzma2Blocks(_ packed: RawSpan, size: Int) -> [(start: Int, unpacked: Int)]? {
        var blocks: [(start: Int, unpacked: Int)] = []
        var position = 0
        var unpacked = 0
        let count = packed.byteCount
        while position < count {
            let control = Int(packed.load(fromByteOffset: position, as: UInt8.self))
            if control == 0 { break }
            let header: Int, unpackedSize: Int, packedSize: Int, resets: Bool
            if control >= 0x80 {
                header = control >= 0xC0 ? 6 : 5
                guard count - position >= header else { return nil }
                unpackedSize = ((control & 0x1F) << 16 | Int(UInt16(bigEndian: packed.load(fromByteOffset: position + 1, as: UInt16.self)))) + 1
                packedSize = Int(UInt16(bigEndian: packed.load(fromByteOffset: position + 3, as: UInt16.self))) + 1
                resets = control >= 0xE0
            } else {
                guard control <= 2, count - position >= 3 else { return nil }
                header = 3
                unpackedSize = Int(UInt16(bigEndian: packed.load(fromByteOffset: position + 1, as: UInt16.self))) + 1
                packedSize = unpackedSize
                resets = control == 1
            }
            if resets { blocks.append((position, unpacked)) }
            position += header + packedSize
            unpacked += unpackedSize
        }
        guard unpacked == size, blocks.first?.start == 0 else { return nil }
        return blocks
    }
}

/// The folder workers: each takes the next segment, reserves its buffers, decodes it chunk by chunk into its table.
enum FolderWorkers {
    /// Runs `count` workers over `segments` until they're all decoded (or the pool closes).
    @concurrent
    static func run(_ archive: ArchiveStorage, segments: [Segment], pool: ChunkPool, count: Int) async {
        let next = RelaxedCounter()
        await withTaskCancellationHandler {
            await withDiscardingTaskGroup { group in
                for _ in 0..<max(1, min(count, segments.count)) {
                    group.addTask {
                        let decoder = FolderDecoder(archive: archive)
                        let block = DecoderStream()
                        while let index = next.claim(below: segments.count) {
                            await decode(segments[index], archive: archive, decoder: decoder, block: block, pool: pool)
                        }
                    }
                }
            }
        } onCancel: {
            pool.close()
        }
    }

    private nonisolated(nonsending) static func decode(
        _ segment: Segment, archive: ArchiveStorage, decoder: FolderDecoder, block: DecoderStream, pool: ChunkPool
    ) async {
        let table = segment.table
        let chunkCount = segment.chunks.count
        let segmentEnd = table.chunkStarts[segment.chunks.upperBound]
        guard await pool.reserve(segment.index, count: min(chunkCount, pool.maximumReservation)) else {
            table.fail(segment.chunks, .cancelled)
            return
        }
        defer { pool.finish(segment.index) }
        let stream: any ByteStream
        do throws(SevenZipError) {
            if let packed = segment.block {
                try block.reset(
                    format: .xz(sizeHint: segmentEnd - table.chunkStarts[segment.chunks.lowerBound]),
                    size: segmentEnd - table.chunkStarts[segment.chunks.lowerBound],
                    prefix: archive.xzPrefix(dictionaryByte: segment.dictionaryByte)
                )
                block.input.reset(file: archive.file, range: packed)
                stream = block
            } else {
                stream = try decoder.start(table.folder)
            }
        } catch {
            table.fail(segment.chunks, error)
            return
        }
        for index in segment.chunks {
            if Task.isCancelled {
                table.fail(index..<segment.chunks.upperBound, .cancelled)
                return
            }
            guard let buffer = await pool.acquire(segment.index) else {
                table.fail(index..<segment.chunks.upperBound, .cancelled)
                return
            }
            let length = table.chunkStarts[index + 1] - table.chunkStarts[index]
            let storage = pool.storage(buffer)
            storage.reuse(length)
            do throws(SevenZipError) {
                let decoded = try unsafe storage.withOutputRawSpan(overwriting: 0..<length) { output throws(SevenZipError) -> Int in
                    while output.freeCapacity > 0, try stream.read(into: &output) {}
                    return output.byteCount
                }
                guard decoded == length else { throw .decoding(.insufficientData, "") }
            } catch {
                pool.release(buffer, segment: segment.index)
                table.fail(index..<segment.chunks.upperBound, error)
                return
            }
            table.publish(index, buffer: buffer)
        }
    }
}

/// Plans an archive's entries into Disk's planner (on the calling task), while the folder workers decode.
struct SevenZipExtractor: ~Copyable {
    private var planner: Planner<SevenZipContentSource>
    private let archive: ArchiveStorage
    private let layout: ExtractionLayout
    private let options: SevenZipExtractionOptions
    private let observer: SevenZipExtractionObserver
    private let record: PlanRecord
    private let source: SevenZipContentSource
    private let umask: mode_t
    /// The name of a file or link the archive names with nothing.
    private let unnamed: String
    /// The entry's path in the destination, built here.
    private var path = [UInt8](repeating: 0, count: Int(PATH_MAX) * 2)
    /// Decodes small links' targets during planning.
    private var linkDecoder: FolderDecoder?

    private init(
        planner: consuming Planner<SevenZipContentSource>, archive: ArchiveStorage, layout: ExtractionLayout,
        options: SevenZipExtractionOptions, observer: SevenZipExtractionObserver, record: PlanRecord, source: SevenZipContentSource,
        unnamed: String
    ) {
        self.planner = planner
        self.archive = archive
        self.layout = layout
        self.options = options
        self.observer = observer
        self.record = record
        self.source = source
        self.unnamed = unnamed
        umask = getumask()
    }

    private consuming func finish() -> Planner<SevenZipContentSource> {
        planner
    }

    @concurrent
    static func extract(
        _ archive: ArchiveStorage, into target: Destination, unnamed: String, options: SevenZipExtractionOptions,
        observer: SevenZipExtractionObserver
    ) async throws(SevenZipError) -> SevenZipSummary {
        let layout = ExtractionLayout(archive, options: options)
        let writers = max(1, options.maxConcurrency ?? DiskDefaults.writers)
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.fileSystemWidth = min(DiskDefaults.fileSystemWidth, writers)
        settings.stopsOnFirstFailure = options.stopsOnFirstFailure
        settings.progress = options.progress
        settings.duplicates = options.duplicates
        let source = SevenZipContentSource(archive: archive, writers: writers, beforeWrite: options.beforeWrite)
        let record = PlanRecord()
        // The totals, from the header, before anything is written.
        var expected = (entries: 0, bytes: 0)
        for entry in archive.entries where !entry.isAnti {
            expected.entries += 1
            if entry.kind == .file { expected.bytes = Self.adding(entry.size, to: expected.bytes) }
        }
        options.progress?.addExpected(entries: expected.entries, bytes: expected.bytes)

        let report: ExtractionReport<SevenZipError>
        do throws(ExtractionError<SevenZipError, SevenZipError>) {
            report = try await Extraction.run(into: target, source: source, settings: settings) {
                (planner: inout Planner<SevenZipContentSource>) async throws(SevenZipError) in
                var extractor = SevenZipExtractor(
                    planner: planner, archive: archive, layout: layout, options: options, observer: observer, record: record, source: source,
                    unnamed: unnamed
                )
                // The workers decode while the entries are planned (and the writers write).
                async let workers: Void = {
                    if let pool = layout.pool {
                        await FolderWorkers.run(archive, segments: layout.segments, pool: pool, count: options.maxDecoders ?? DiskDefaults.writers)
                    }
                }()
                var failure: SevenZipError?
                do throws(SevenZipError) {
                    try await extractor.planEntries()
                } catch {
                    failure = error
                    // Stop the workers: nothing more will be written.
                    layout.pool?.close()
                    for segment in layout.segments {
                        segment.table.fail(segment.chunks, .cancelled)
                    }
                }
                await workers
                if failure == nil {
                    do throws(SevenZipError) {
                        try extractor.fillLinks()
                    } catch {
                        failure = error
                    }
                }
                planner = extractor.finish()
                if let failure { throw failure }
            }
        } catch {
            target.close()
            switch error {
            case let .plan(error), let .source(error): throw error
            case let .disk(error): throw SevenZipError(error)
            }
        }
        target.close()

        // Disk's failures (writing, making directories and links), with the source's own errors for what it failed.
        var failures = record.failures
        for failure in report.failures {
            guard failure.tag >= 0, failure.tag < archive.entries.count else { continue }
            // A reserved link whose target failed: its own failure is recorded, not Disk's (no target).
            if record.failedLinks.contains(failure.tag) { continue }
            let entry = archive.entries[failure.tag]
            let error: SevenZipError = switch failure.error {
            case let .disk(error): SevenZipError(error)
            case let .source(error): error
            }
            failures.append(SevenZipExtractionFailure(entry: entry, path: FilePath(failure.path), error: error))
        }
        failures.sort { $0.entry.index < $1.entry.index }
        var summary = SevenZipSummary(failures: failures, report: report)
        // Archive Utility counts a 7z's names decomposed (Disk counted them as planned: as stored).
        summary.report.topLevelNames = record.topLevel.names
        return summary
    }

    /// `total` plus `size`, saturating.
    private static func adding(_ size: UInt64, to total: Int) -> Int {
        let (sum, overflow) = total.addingReportingOverflow(Int(clamping: size))
        return overflow ? .max : sum
    }

    // MARK: Planning

    private mutating func planEntries() async throws(SevenZipError) {
        for entry in archive.entries {
            if Task.isCancelled { throw .cancelled }
            do throws(SevenZipError) {
                try await plan(entry)
            } catch {
                if error.isCancellation || error == .disk(.stopped) || options.stopsOnFirstFailure { throw error }
                record.failures.append(SevenZipExtractionFailure(entry: entry, path: FilePath(entry.path), error: error))
                // Its chunks aren't needed.
                if entry.folder >= 0 { releaseChunks(entry, entry.substream - archive.database.folders[entry.folder].substreams.lowerBound) }
            }
        }
    }

    private func folderPlan(_ entry: SevenZipEntry) -> FolderPlan? {
        entry.folder >= 0 ? layout.folders[entry.folder] : nil
    }

    /// Plans one entry.
    private mutating func plan(_ entry: SevenZipEntry) async throws(SevenZipError) {
        let substream = entry.folder >= 0 ? entry.substream - archive.database.folders[entry.folder].substreams.lowerBound : -1
        if entry.isAnti {
            observer.onEvent?(.skipped(entry))
            releaseChunks(entry, substream)
            return
        }
        // The name, cleaned (a leading `/`, `.` and `..` components removed, as 7-Zip removes them). A file or link with
        // none is named after the archive, as `7zz x` names it.
        let isUnnamed = entry.path.isEmpty && entry.kind != .directory
        let name = isUnnamed ? unnamed : entry.path
        let nameBytes = name.utf8.span.bytes
        if path.count < nameBytes.byteCount { path = [UInt8](repeating: 0, count: nameBytes.byteCount * 2) }
        let sanitized: EntryPath.Sanitized
        do throws(DiskError) {
            sanitized = try path.withOutputRawSpan(overwritingFrom: 0) { output throws(DiskError) in
                try EntryPath.sanitize(nameBytes, into: &output)
            }
        } catch {
            throw SevenZipError(error)
        }
        let count = sanitized.count
        guard count > 0 else {
            // A directory named nothing (`.`, `/`) is the destination itself; a file or link would be lost silently.
            guard entry.kind == .directory else { throw .disk(.unsafePath(entry.path)) }
            observer.onEvent?(.skipped(entry))
            return
        }
        if sanitized.adjusted || isUnnamed { observer.onEvent?(.pathAdjusted(entry, path: relativePath(count))) }
        let entryPath: EntryPath
        do throws(DiskError) {
            entryPath = try EntryPath(validating: path.span.bytes.extracting(0..<count))
        } catch {
            throw SevenZipError(error)
        }
        // Every named entry's, as Archive Utility counts them (dropped duplicates and failures included).
        record.topLevel.add(path.span.bytes.extracting(0..<count))
        let tag = entry.index
        var metadata = EntryMetadata(mode: mode(of: entry))
        if options.restoresTimestamps, entry.kind != .symbolicLink || options.restoresLinkTimestamps {
            metadata.times = EntryTimes(modification: entry.modificationTime, creation: entry.creationTime, access: entry.accessTime)
        }

        if entry.kind == .directory {
            observer.onEvent?(.creatingDirectory(entry, path: relativePath(count)))
            do throws(DiskError) {
                try planner.directory(entryPath, metadata: metadata, tag: tag)
            } catch {
                throw SevenZipError(error)
            }
            return
        }

        // A folder that can't be decoded fails its entries before anything is made.
        if case let .failed(error) = folderPlan(entry) { throw error.named(entry.path, encrypted: archive.blamesPassword(entry.isEncrypted)) }

        if entry.kind == .symbolicLink {
            // Refused before anything is read or allocated for it (its chunks are given back by the caller).
            if SevenZipArchive.isOversizedLink(entry) { throw .unsupportedFeature("a symbolic link target of \(entry.size) bytes") }
            // Planned in archive order (Disk makes links after the files, so nothing is written through one). A
            // segmented folder's target comes when the folder is decoded: its path is claimed now, the target given then
            // (`fillLinks`).
            let linkMetadata = EntryMetadata(times: metadata.times)
            if case .segmented = folderPlan(entry) {
                do throws(DiskError) {
                    let reservation = try planner.reserveSymbolicLink(entryPath, metadata: linkMetadata, tag: tag)
                    record.links.append(PlanRecord.Link(entry: entry.index, path: Array(path[0..<count]), reservation: reservation))
                } catch {
                    throw SevenZipError(error)
                }
                return
            }
            let target = try Self.linkTarget(entry, plan: folderPlan(entry), archive: archive, decoder: &linkDecoder)
            observer.onEvent?(.linking(entry, path: relativePath(count), destination: String(decoding: target, as: UTF8.self)))
            do throws(DiskError) {
                try planner.symbolicLink(entryPath, target: target.span.bytes, metadata: linkMetadata, tag: tag)
            } catch {
                throw SevenZipError(error)
            }
            return
        }

        // A file. Names that clean to the same path (`a`, `./a`, `d//a`), or that the volume folds together, are one
        // item: Disk keeps the first or the last, or fails the later (`options.duplicates`).
        observer.onEvent?(.extracting(entry, path: relativePath(count)))
        let contents: SevenZipContentSource.Contents = switch folderPlan(entry) {
        case nil:
            .init(kind: .empty, entry: Int32(entry.index), table: nil, substream: -1, offset: 0)
        case let .stored(offset):
            .init(kind: .stored, entry: Int32(entry.index), table: nil, substream: -1, offset: offset + entry.folderOffset)
        case let .segmented(table):
            .init(kind: .segmented, entry: Int32(entry.index), table: table, substream: Int32(substream), offset: 0)
        case .decoded, .failed:
            .init(kind: .decoded, entry: Int32(entry.index), table: nil, substream: -1, offset: 0)
        }
        do throws(DiskError) {
            try await planner.file(entryPath, size: Int(entry.size), contents: contents, metadata: metadata, tag: tag)
        } catch {
            throw SevenZipError(error)
        }
    }

    /// A stored or small folder's link target, read now (`decoder` made on the first).
    private static func linkTarget(
        _ entry: SevenZipEntry, plan: FolderPlan?, archive: ArchiveStorage, decoder: inout FolderDecoder?
    ) throws(SevenZipError) -> [UInt8] {
        if case let .stored(offset) = plan {
            // Unsafe: a copy of the mapping's bytes for the link. Safe: within the pack stream (checked with the
            // header), copied at once while `archive` keeps the mapping.
            let bytes = unsafe archive.file.buffer((offset + entry.folderOffset)..<(offset + entry.folderOffset + Int(entry.size)))
            return unsafe Array(bytes)
        }
        if decoder == nil { decoder = FolderDecoder(archive: archive) }
        return try SevenZipArchive.read(entry, of: archive, decoder: decoder!)
    }

    /// A segmented entry not planned: its chunks aren't needed. (A file's, or a link's too long to capture.)
    private func releaseChunks(_ entry: SevenZipEntry, _ substream: Int) {
        guard entry.kind == .file || SevenZipArchive.isOversizedLink(entry), case let .segmented(table) = folderPlan(entry) else { return }
        table.releaseAll(file: substream)
    }

    /// The mode an entry gets, as `7zz x` leaves it: the archived Unix mode (special bits only if asked) less the
    /// umask, directories always writable by their owner; without one, 0644 or 0755 less the umask, a file marked
    /// read-only (Windows' attribute) without its write bits.
    private func mode(of entry: SevenZipEntry) -> UInt16 {
        let mask: UInt16 = options.keepsSpecialBits ? 0o7777 : 0o777
        let umask = UInt16(truncatingIfNeeded: umask)
        var mode: UInt16
        if let archived = entry.mode {
            mode = archived & mask & ~umask
        } else {
            mode = (entry.kind == .directory ? 0o755 : 0o644) & ~umask
            if entry.kind == .file, let attributes = entry.attributes, attributes & 1 != 0 { mode &= ~0o222 }
        }
        if entry.kind == .directory { mode |= 0o200 }
        return mode
    }

    private func relativePath(_ count: Int) -> FilePath {
        FilePath(String(decoding: path[0..<count], as: UTF8.self))
    }

    /// Gives the segmented folders' links their targets, once the folders are decoded (their paths were claimed in
    /// archive order): Disk makes the links after the files.
    private mutating func fillLinks() throws(SevenZipError) {
        for link in record.links {
            let entry = archive.entries[link.entry]
            guard case let .segmented(table) = folderPlan(entry) else { continue }
            let substream = entry.substream - archive.database.folders[entry.folder].substreams.lowerBound
            // Every segmented link's substream is captured (`ExtractionLayout`): one that isn't stays without a target,
            // which Disk reports.
            guard let index = table.linkSubstreams.firstIndex(of: substream) else { continue }
            switch table.capture(index) {
            case let .success(bytes):
                // Only now known (its folder was being decoded): its event comes late.
                observer.onEvent?(.linking(entry, path: FilePath(String(decoding: link.path, as: UTF8.self)), destination: String(decoding: bytes, as: UTF8.self)))
                if let crc = entry.crc, CRC32.checksum(bytes.span.bytes) != crc {
                    let error = SevenZipError.crcMismatch("", expected: crc, actual: CRC32.checksum(bytes.span.bytes))
                    try linkFailed(entry, link, error.named(entry.path, encrypted: archive.blamesPassword(entry.isEncrypted)))
                    continue
                }
                do throws(DiskError) {
                    try planner.fillSymbolicLink(link.reservation, target: bytes.span.bytes)
                } catch {
                    // Stopped, or a target too long with `stopsOnFirstFailure` (Disk recorded it otherwise).
                    throw SevenZipError(error)
                }
            case let .failure(error):
                try linkFailed(entry, link, error.named(entry.path, encrypted: archive.blamesPassword(entry.isEncrypted)))
            }
        }
    }

    /// A reserved link whose target couldn't be read: its failure, thrown or recorded (Disk's own for it, a reservation
    /// without a target, is left out of the summary).
    private func linkFailed(_ entry: SevenZipEntry, _ link: PlanRecord.Link, _ error: SevenZipError) throws(SevenZipError) {
        if options.stopsOnFirstFailure || error.isCancellation { throw error }
        record.failures.append(SevenZipExtractionFailure(entry: entry, path: FilePath(String(decoding: link.path, as: UTF8.self)), error: error))
        record.failedLinks.insert(link.entry)
    }
}

/// What planning keeps for the end of the extraction: failures planning found, the links whose targets come later, and
/// the archive's top-level names.
final class PlanRecord {
    /// A segmented folder's link: its path claimed, its target given once the folder is decoded.
    struct Link {
        var entry: Int
        var path: [UInt8]
        var reservation: LinkReservation
    }

    var failures: [SevenZipExtractionFailure] = []
    var links: [Link] = []
    /// Reserved links whose targets failed (their own failures are in `failures`).
    var failedLinks: Set<Int> = []
    var topLevel = DecomposedTopLevelNames()
}

/// The archive's top-level names, decomposed (`fileSystemRepresentation`), as Archive Utility counts a 7z's: an
/// entry's first component, exact bytes after decomposing. Decomposes only non-ASCII names, and only one that differs
/// from the last one decomposed (an archive's entries share a few first components), and stops once there are two.
struct DecomposedTopLevelNames {
    private(set) var names = TopLevelNames()
    /// The last non-ASCII first component, as stored.
    private var lastRaw: [UInt8] = []

    /// Adds an entry's cleaned path (`path`, its first component counted).
    mutating func add(_ path: RawSpan) {
        guard !names.hasOthers else { return }
        var end = 0
        var ascii = true
        while end < path.byteCount {
            let byte = path.load(fromByteOffset: end, as: UInt8.self)
            if byte == UInt8(ascii: "/") { break }
            if byte >= 0x80 { ascii = false }
            end += 1
        }
        let component = path.extracting(0..<end)
        if ascii {
            names.add(component)
            return
        }
        if lastRaw.span.bytes.bytesEqual(component) { return }
        lastRaw = [UInt8](copying: component)
        let decoded = String(decoding: lastRaw, as: UTF8.self)
        // Unsafe: `fileSystemRepresentation` returns a pointer to a C string. Safe: NUL-terminated, valid until the
        // autorelease pool drains (after this statement at the earliest); `strlen` and the copy read it at once.
        let decomposed = unsafe (decoded as NSString).fileSystemRepresentation
        let bytes = unsafe [UInt8](UnsafeRawBufferPointer(start: decomposed, count: strlen(decomposed)))
        names.add(bytes.span.bytes)
    }
}

extension SevenZipArchive {
    /// The longest link target is under this: a longer one is refused before anything is decoded or allocated for it
    /// (its size is only claimed).
    static let maximumLinkTarget = Int(PATH_MAX) * 4

    /// Whether `entry` is a link whose target is too long to read: refused, as a file it would be in its folder's data.
    static func isOversizedLink(_ entry: SevenZipEntry) -> Bool {
        entry.kind == .symbolicLink && entry.size >= UInt64(maximumLinkTarget)
    }

    /// Reads a small entry's data whole (a link's target), with `decoder`, checked against its CRC.
    static func read(_ entry: SevenZipEntry, of archive: ArchiveStorage, decoder: FolderDecoder) throws(SevenZipError) -> [UInt8] {
        let size = Int(entry.size)
        guard size < maximumLinkTarget else { throw .unsupportedFeature("a symbolic link target of \(size) bytes") }
        var bytes: [UInt8] = []
        do throws(SevenZipError) {
            let stream = try decoder.start(entry.folder)
            // The link is its folder's only data (a decoded folder holds one substream).
            try bytes.append(writingUpTo: size) { (output: inout OutputRawSpan) throws(SevenZipError) in
                while output.freeCapacity > 0, try stream.read(into: &output) {}
            }
            guard bytes.count == size else { throw .decoding(.insufficientData, "") }
            if let crc = entry.crc, CRC32.checksum(bytes.span.bytes) != crc {
                throw .crcMismatch("", expected: crc, actual: CRC32.checksum(bytes.span.bytes))
            }
        } catch {
            throw error.named(entry.path, encrypted: archive.blamesPassword(entry.isEncrypted))
        }
        return bytes
    }
}
