internal import Bytes
public import BytesAsync
internal import BytesCompression
public import Disk
import Foundation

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

/// Settings for ``SevenZipArchive/extract(into:options:observer:)`` and ``SevenZipArchive/verify(password:)``.
public struct SevenZipExtractionOptions: Sendable {
    /// Creates options with the defaults below, for a machine with `resources` (this one, unless said).
    public init(resources: SystemResources = .current) {
        self.resources = resources
        disk = ExtractionSettings(resources: resources)
        decodingMemory = resources.decodedChunkMemory
        decoderMemory = resources.dictionaryMemory
    }

    /// The machine ``maxDecoders`` is chosen for when it's `nil`.
    public var resources: SystemResources

    /// Disk's settings for the extraction, used as they are but for `fileSystemWidth`, which is at most `writers`:
    ///
    /// - `writers`: the most files written at once (at least 1; default one per performance core).
    /// - `duplicates`: what to do with an entry that's the same item as an earlier one on the destination's volume: one
    ///   path named twice, or names the volume folds together (case, NFC and NFD). The default, `.keepLast`, is `7zz x
    ///   -y`'s: the later entry wins (without `-y` 7-Zip asks, and an answer of "skip all", `-aos`, is `.keepFirst`).
    ///   Archive Utility keeps the first. Unlike 7-Zip, a file never replaces a directory or a directory a file: the
    ///   later fails without stopping the extraction (`7zz -y` replaces an empty directory with the file).
    /// - `stopsOnFirstFailure`: stop at the first entry that fails (and throw it), the default, or record failures and
    ///   go on.
    /// - `progress`: where entries and bytes are counted as they're written, for a client to poll. Its totals are set
    ///   from the header before anything is written.
    /// - `collectsTimings`: Disk's time per kind of work, in the summary's report.
    public var disk: ExtractionSettings
    /// What to do when an item already exists at an entry's path: Disk's policy (fail, replace, skip). Items an earlier
    /// entry made are `disk.duplicates`' to decide.
    public var existingItems = ExistingItemPolicy.fail
    /// Apply the archive's times (modification; access and creation when stored) to files and directories.
    public var restoresTimestamps = true
    /// Apply the archive's times to symbolic links themselves, as `7zz x` does.
    public var restoresLinkTimestamps = true
    /// Keep setuid, setgid, and sticky bits from the archive's Unix modes (stripped by default).
    public var keepsSpecialBits = false
    /// The password for encrypted data, instead of the one the archive was opened with.
    public var password: String?
    /// The entries to extract, by ``SevenZipEntry/index`` (`nil`: every entry). Others aren't checked (a missing
    /// password or an unsupported method of theirs fails nothing), planned, or announced; folders with none of the
    /// entries aren't decoded, and a solid folder is decoded only up to its last selected entry. Folders above a
    /// selected entry are made with default metadata. 7z has no links by path: `sources` are passed over.
    public var subset: EntrySubset?
    /// Whether every folder is decoded: its readers then ask for the archive ahead of them as one file.
    var readsWhole: Bool { subset == nil }
    /// The most folders (and LZMA2 blocks) decoded at once by the folder workers, and by verification. `nil`: every
    /// core, fewer writing to a slow disk (`SystemResources.archiveDecoders(into:)`).
    public var maxDecoders: Int?
    /// ``maxDecoders``, or the machine's for work whose items take `memory` bytes of ``decoderMemory`` in all.
    func decoders(into output: DecodedOutput, items: Int, memory: Int) -> Int {
        max(1, maxDecoders ?? resources.archiveDecoders(into: output, each: memory / max(1, items), within: decoderMemory))
    }

    /// The most memory the folder workers' chunks take (decoded data waiting for its writers). Default: the machine's
    /// `SystemResources.decodedChunkMemory` (768 MiB on an M3 Ultra, 256 MiB on an M1).
    public var decodingMemory: Int
    /// The most memory the decoders' windows and models take at once (LZMA's and LZMA2's dictionaries, each capped at
    /// what its folder or block decodes to; PPMd's model, whole; bzip2's workspace), estimated from the header before a
    /// folder is decoded. Default: the machine's `SystemResources.dictionaryMemory` (1 GiB on an M3 Ultra, 512 MiB with
    /// 8 GB of memory).
    ///
    /// The folder workers take their folders' and blocks' shares in archive order, so the earliest is never starved; a
    /// folder needing more than all of it decodes alone. The writers, which decode folders holding one small file, take
    /// a share from a budget of this size of their own for a model over 20 MiB (a PPMd model or LZMA window larger
    /// than 7-Zip's defaults), and give its memory back after the file; so does verification. Models up to 20 MiB are
    /// counted while they decode but kept by their decoder afterwards (one per writer, two per folder worker), outside
    /// the budget, so archives at the defaults don't make them again. Lower it to decode fewer large-dictionary folders
    /// at once.
    public var decoderMemory: Int
    /// The folder workers' chunks: the unit decoded data is handed to the writers in. (For tests: many chunks from
    /// small archives.)
    package var chunkSize = 4 << 20
    /// LZMA2 blocks are merged into segments of at least this much output (one worker decodes a segment).
    package var minimumSegment = 16 << 20
    /// The largest model (``FolderDecoder/Memory/model``) a decoder keeps across folders; the writers and verification
    /// budget only models larger than this. (For tests: 0 budgets every folder.)
    package var keptMemory = FolderDecoder.keptMemory
    /// Called by a writer before it writes a file, with the entry's index (for tests: delaying one entry forces an
    /// order on writers that would otherwise race).
    package var beforeWrite: (@Sendable (_ entry: Int) async -> Void)?
    /// Called by verification before it decodes a folder (once, before its first run: later runs may already be
    /// decoding), with the folder's index (for tests: cancelling mid-way). Folders with no entry's data aren't decoded.
    package var beforeVerify: (@Sendable (_ folder: Int) async -> Void)?
    /// Called once the extraction's or verification's decoders are done, with the most decoder memory their budgets
    /// granted at once (the larger of the folder workers' and the writers'): for tests of ``decoderMemory``.
    package var decoderMemoryHeld: (@Sendable (_ largest: Int) -> Void)?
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
    /// - Throws: The first failure, with the options' `disk.stopsOnFirstFailure` (files extracted before it stay; a file
    ///   that failed is removed); ``SevenZipError/cancelled`` if the task is cancelled; ``SevenZipError/disk(_:)`` if
    ///   the destination can't be used.
    @concurrent @discardableResult
    func extract(
        into destination: Destination, options: SevenZipExtractionOptions = .init(), observer: SevenZipExtractionObserver = .init()
    ) async throws(SevenZipError) -> SevenZipSummary {
        let target = try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in
            try destination.reopened(with: Self.destinationOptions(options, quarantine: destination.options.quarantine))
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
        let target = try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in
            try Destination(path.absolute, options: Self.destinationOptions(options, quarantine: nil))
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

    /// Decodes every entry and checks its CRC, writing nothing (`7zz t`): the failures, in archive order (empty if the
    /// archive is intact).
    ///
    /// - Parameter password: The password for encrypted data, instead of the one the archive was opened with.
    /// - Throws: ``SevenZipError/cancelled`` if the task is cancelled before every folder was checked (the failures
    ///   found until then would make the unchecked ones look intact).
    @concurrent
    func verify(password: String? = nil) async throws(SevenZipError) -> [SevenZipExtractionFailure] {
        var options = SevenZipExtractionOptions()
        options.password = password
        return try await verify(options: options)
    }

    /// ``verify(password:)`` with the options' password, `maxDecoders` and `decoderMemory` (and their hooks, for tests).
    ///
    /// - Throws: As ``verify(password:)``.
    @concurrent
    func verify(options: SevenZipExtractionOptions) async throws(SevenZipError) -> [SevenZipExtractionFailure] {
        try await SevenZipVerifier.verify(storage(for: options), options: options)
    }

    /// The storage for an extraction: this archive's (with whether its password is verified), or one with the options'
    /// other password.
    internal func storage(for options: SevenZipExtractionOptions) -> ArchiveStorage {
        guard let password = options.password else { return storage }
        // Cleared when it goes: here, if it's the one the archive has, or with the last who holds the storage made for it.
        let bytes = AESProperties.passwordBytes(password)
        if bytes == storage.password { return storage }
        return ArchiveStorage(
            parts: storage.parts, end: storage.end, database: storage.database, entries: storage.entries, password: bytes, keys: storage.keys,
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
    /// None of its entries is extracted (``SevenZipExtractionOptions/subset``): not checked or decoded.
    case unneeded
}

/// A run of a folder's data one worker decodes.
struct Segment: Sendable {
    let table: FolderTable
    /// The segment's number in the pool.
    let index: Int
    /// Its chunks in the table.
    let chunks: Range<Int>
    /// For an independent run: its packed bytes in the archive, and how they're decoded. `nil`: the folder's coder graph.
    let block: Range<Int>?
    let format: RunFormat?
    /// The decoder memory it takes (``FolderDecoder/memory(of:in:output:)``): its share of the budget.
    let memory: FolderDecoder.Memory
}

/// Decides how each folder is extracted, and cuts the segmented ones into segments.
struct ExtractionLayout {
    var folders: [FolderPlan] = []
    var segments: [Segment] = []
    var pool: AsyncSegmentBufferPool?
    /// The folder workers.
    var decoders = 1
    /// The folder workers' decoder memory (``SevenZipExtractionOptions/decoderMemory``), granted by segment.
    var budget: AsyncOrderedByteBudget?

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
            if let subset = options.subset, subset.membership(of: entry.index) != .selected { continue }
            isLink[entry.substream] = true
        }
        // With a subset: each folder's last selected substream (its index in the folder, -1 for none), and which
        // substreams are selected. Unselected ones are given back as soon as their chunks are decoded.
        var lastSelected: [Int]?
        var selected: [Bool]?
        if let subset = options.subset {
            var last = [Int](repeating: -1, count: database.folders.count)
            var substreams = [Bool](repeating: false, count: database.substreamSizes.count)
            for entry in archive.entries where entry.folder >= 0 && entry.substream >= 0 && subset.membership(of: entry.index) == .selected {
                last[entry.folder] = max(last[entry.folder], entry.substream - database.folders[entry.folder].substreams.lowerBound)
                substreams[entry.substream] = true
            }
            lastSelected = last
            selected = substreams
        }
        struct Pending {
            var folder: Int
            var chunkStarts: [Int]
            var chunkSegments: [Int32]
            var blocks: [(chunks: Range<Int>, block: Range<Int>?, memory: FolderDecoder.Memory)]
            var format: RunFormat?
        }
        var pending: [Pending] = []
        var segmentCount = 0
        folders.reserveCapacity(database.folders.count)
        for (index, folder) in database.folders.enumerated() {
            // The end of the last selected substream's data: the folder is decoded that far (a run of LZMA2 blocks
            // holding it to the run's end). A folder with none isn't checked or decoded.
            var selectedEnd = Int.max
            if let lastSelected {
                guard lastSelected[index] >= 0 else {
                    folders.append(.unneeded)
                    continue
                }
                let first = folder.substreams.lowerBound
                selectedEnd = 0
                for substream in first...(first + lastSelected[index]) {
                    selectedEnd += database.substreamSizes[substream]
                }
            }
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
            // Segments: independent runs (LZMA2 blocks merged to at least `minimumSegment`), or the whole folder.
            let split = Self.independentRuns(folder, in: archive, size: size, minimumSegment: minimumSegment)
            var plan = Pending(folder: index, chunkStarts: [], chunkSegments: [], blocks: [], format: split?.format)
            plan.chunkStarts.reserveCapacity(size / chunkSize + 2)
            var runs = split?.runs ?? [Run(output: 0..<min(size, selectedEnd), packed: nil)]
            // Runs past the last selected substream aren't decoded (the first is always kept).
            if selectedEnd < size, split != nil { runs = Array(runs.prefix { $0.output.lowerBound < max(selectedEnd, 1) }) }
            let decodedEnd = runs.last!.output.upperBound
            for run in runs {
                let first = plan.chunkStarts.count
                var offset = run.output.lowerBound
                repeat {
                    plan.chunkStarts.append(offset)
                    plan.chunkSegments.append(Int32(segmentCount))
                    offset += chunkSize
                } while offset < run.output.upperBound
                // A block run's dictionary is capped at what it decodes to; the whole folder's coders at theirs.
                let memory = FolderDecoder.memory(of: folder, in: archive, output: run.packed == nil ? nil : run.output.count)
                plan.blocks.append((first..<plan.chunkStarts.count, run.packed, memory))
                segmentCount += 1
            }
            plan.chunkStarts.append(decodedEnd)
            pending.append(plan)
            folders.append(.decoded) // Replaced below, once the pool exists.
        }
        guard !pending.isEmpty else { return }
        let memory = pending.reduce(0) { $1.blocks.reduce($0) { $0 + $1.memory.total } }
        decoders = options.decoders(into: .files, items: segmentCount, memory: memory)
        let capacity = max(options.decodingMemory / chunkSize, 2)
        let pool = AsyncSegmentBufferPool(
            segments: segmentCount, bufferSize: chunkSize, capacity: capacity,
            maximumReservation: max(2, min(16, capacity / decoders))
        )
        self.pool = pool
        budget = AsyncOrderedByteBudget(capacity: options.decoderMemory)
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
            // Unselected substreams need no chunk: theirs go back as they're decoded.
            if let selected {
                for (local, substream) in folder.substreams.enumerated() where !selected[substream] {
                    table.releaseAll(file: local)
                }
            }
            for block in plan.blocks {
                segments.append(Segment(
                    table: table, index: segmentIndex, chunks: block.chunks, block: block.block, format: plan.format,
                    memory: block.memory
                ))
                segmentIndex += 1
            }
        }
    }

    /// Stops the folder workers (planning failed: nothing more will be written): every wait in the pool and the budget
    /// ends, and every segment's chunks fail for the writers waiting on them.
    func stop() {
        pool?.close()
        budget?.close()
        for segment in segments {
            segment.table.fail(segment.chunks, .cancelled)
        }
    }

    /// A part of a folder's output decoded on its own.
    struct Run {
        /// The folder's output it decodes.
        var output: Range<Int>
        /// Its packed bytes in the archive, for a decoder of its own; `nil`: the whole folder, through its coders.
        var packed: Range<Int>?
    }

    /// A folder of one coder over one pack stream, cut where decoding can start afresh into runs, each decodable on its
    /// own: LZMA2 at its dictionary resets, Brotli and LZ4 at their chunks. `nil` for any other folder, or one that makes a
    /// single run. Extraction's segments and verification's items both.
    ///
    /// - Parameter minimumSegment: The least output of a run of LZMA2 blocks (the last may be shorter). The other formats'
    ///   chunks are runs of their own from ``chunkRunSize`` up: 7-Zip-zstd decodes each on a thread.
    static func independentRuns(
        _ folder: Folder, in archive: ArchiveStorage, size: Int, minimumSegment: Int
    ) -> (format: RunFormat, runs: [Run])? {
        let database = archive.database
        let coder = database.coders[folder.coders.lowerBound]
        guard folder.coders.count == 1, folder.packedInputs.count == 1 else { return nil }
        let stream = folder.firstPackStream
        let packed = database.packOffsets[stream]..<database.packOffsets[stream + 1]
        switch coder.method {
        case Coder.Method.lzma2:
            guard let byte = database.properties[coder.properties].first,
                  let blocks = lzma2Blocks(archive.parts, packed, size: size),
                  let runs = runs(blocks, packed: packed, size: size, minimumSegment: minimumSegment) else { return nil }
            return (.lzma2(dictionarySize: FolderDecoder.lzma2DictionarySize(byte)), runs)
        case Coder.Method.brotli, Coder.Method.lz4:
            let isBrotli = coder.method == Coder.Method.brotli
            guard let chunks = framedChunks(archive.parts, packed, size: size, isBrotli: isBrotli),
                  let runs = runs(chunks, packed: packed, size: size, minimumSegment: min(minimumSegment, chunkRunSize)) else { return nil }
            return (isBrotli ? .brotli : .lz4, runs)
        default:
            return nil
        }
    }

    /// The least output of a run of Brotli or LZ4 chunks: less than the 3 MiB and 4 MiB 7-Zip-zstd cuts at its default
    /// levels, so only smaller ones are put together.
    static let chunkRunSize = 3 << 20

    /// Where each chunk of 7-Zip-zstd's Brotli or LZ4 starts, packed and unpacked: `nil` when `range` isn't chunks from end
    /// to end, or their sizes don't make `size`.
    ///
    /// LZ4's frames state their sizes. Brotli's chunks state theirs in 64 KiB units, rounded up: exact for full chunks, so
    /// they're believed when every one but the last has the same, and the last's rounds to what it states.
    static func framedChunks(_ archive: MappedParts, _ range: Range<Int>, size: Int, isBrotli: Bool) -> [(start: Int, unpacked: Int)]? {
        var chunks: [(start: Int, unpacked: Int)] = []
        var scratch: RawStorage?
        var position = 0, unpacked = 0, unit = 0, last = 0
        // The sums stop at `size` and the range's end: neither can overflow.
        while position < range.count {
            let head = (range.lowerBound + position)..<min(range.upperBound, range.lowerBound + position + 12 + FrameHeaders.maximumByteCount)
            let chunk: (byteCount: Int, output: Int)? = archive.withBytes(head, scratch: &scratch) { bytes in
                if isBrotli {
                    return BrotliChunkHeader(bytes).map { (BrotliChunkHeader.byteCount + $0.packedSize, $0.roundedSize) }
                }
                // A skippable frame holding the packed size of the frame after it.
                guard bytes.byteCount > 12, bytes.load(fromByteOffset: 0, as: UInt32.self).littleEndian == BrotliChunkHeader.magic,
                      bytes.load(fromByteOffset: 4, as: UInt32.self).littleEndian == 4,
                      let output = FrameHeaders.lz4ContentSize(bytes.extracting(droppingFirst: 12)) else { return nil }
                return (12 + Int(bytes.load(fromByteOffset: 8, as: UInt32.self).littleEndian), output)
            }
            guard let chunk, chunk.output > 0, chunk.byteCount <= range.count - position else { return nil }
            // As many as the first says there are, if they're alike; no more than a page of them on its word.
            if chunks.isEmpty { chunks.reserveCapacity(min(size / chunk.output + 1, 1024)) }
            chunks.append((position, unpacked))
            position += chunk.byteCount
            if isBrotli {
                if chunks.count == 1 { unit = chunk.output }
                // A shorter one before the last: its size isn't known.
                guard chunks.count == 1 || last == unit else { return nil }
                last = chunk.output
                guard position < range.count else { break }
            }
            guard chunk.output <= size - unpacked else { return nil }
            unpacked += chunk.output
        }
        if isBrotli {
            let rest = size - unpacked
            guard rest > 0, rest <= last, last - rest < 1 << 16 else { return nil }
        } else if unpacked != size {
            return nil
        }
        return chunks
    }

    /// `blocks` (each decodable on its own, over the bytes `packed`) put together into runs of at least `minimumSegment` bytes
    /// of output (the last may be shorter); `nil` when that makes one.
    private static func runs(_ blocks: [(start: Int, unpacked: Int)], packed: Range<Int>, size: Int, minimumSegment: Int) -> [Run]? {
        guard blocks.count >= 2 else { return nil }
        var runs: [Run] = []
        runs.reserveCapacity(min(blocks.count, size / max(minimumSegment, 1) + 1))
        var runStart = 0
        for next in 1...blocks.count {
            let end = next < blocks.count ? blocks[next].unpacked : size
            let packedEnd = next < blocks.count ? blocks[next].start : packed.count
            if end - blocks[runStart].unpacked >= minimumSegment || next == blocks.count {
                let start = packed.lowerBound + blocks[runStart].start
                runs.append(Run(output: blocks[runStart].unpacked..<end, packed: start..<(packed.lowerBound + packedEnd)))
                runStart = next
            }
        }
        return runs.count > 1 ? runs : nil
    }

    /// The dictionary resets of a raw LZMA2 stream, `range` of the archive, of `size` bytes of output: where each block
    /// starts, packed and unpacked. `nil` if the stream can't be split there (it doesn't start with a reset, or doesn't
    /// add up).
    static func lzma2Blocks(_ archive: MappedParts, _ range: Range<Int>, size: Int) -> [(start: Int, unpacked: Int)]? {
        var blocks: [(start: Int, unpacked: Int)] = []
        var position = 0
        var unpacked = 0
        var scratch: RawStorage?
        // The bytes looked at: all of them, or a volume's, and the few around a volume's end that hold a chunk's header.
        var run = archive.run(at: range)
        while true {
            let part = run
            let isWhole = position + part.range.count == range.count
            guard let scan = lzma2Chunks(part.bytes, in: part, isWhole: isWhole, at: position, unpacked: &unpacked, into: &blocks) else { return nil }
            position += scan.scanned
            if scan.ended || position >= range.count { break }
            // The next chunk's header: in the next volume, or cut by this one's end.
            let here = range.lowerBound + position
            run = archive.run(at: here..<range.upperBound)
            guard run.range.count < Self.lzma2HeaderSize, run.range.count < range.count - position else { continue }
            let header = here..<min(here + Self.lzma2HeaderSize, range.upperBound)
            let cut = archive.withBytes(header, scratch: &scratch) {
                lzma2Chunks($0, in: nil, isWhole: header.upperBound == range.upperBound, at: position, unpacked: &unpacked, into: &blocks)
            }
            guard let cut else { return nil }
            position += cut.scanned
            if cut.ended || position >= range.count { break }
            run = archive.run(at: (range.lowerBound + position)..<range.upperBound)
        }
        guard unpacked == size, blocks.first?.start == 0 else { return nil }
        return blocks
    }

    /// How much of a stream the walk over its chunks reads ahead.
    static let walkedAhead = 256 << 20

    /// The most bytes an LZMA2 chunk's header takes.
    static let lzma2HeaderSize = 6

    /// Goes over the chunks whose headers are in `packed`, `start` bytes into the stream (its rest, when `isWhole`).
    ///
    /// `part` is where `packed` is mapped: asked for ahead of the walk, which a cold archive would stop at every chunk (a page
    /// fault each, one after another), and which the decoders then find there; the first ``walkedAhead`` bytes of it, so a huge
    /// stream isn't read whole before anything is decoded.
    ///
    /// - Returns: How far it got: the next chunk's header, which `packed` doesn't hold, or (`ended`) the stream's end
    ///   marker. `nil` for what isn't a chunk.
    private static func lzma2Chunks(
        _ packed: RawSpan, in part: MappedParts.Part?, isWhole: Bool, at start: Int, unpacked total: inout Int, into blocks: inout [(start: Int, unpacked: Int)]
    ) -> (scanned: Int, ended: Bool)? {
        var position = 0
        var unpacked = total
        defer { total = unpacked }
        let count = packed.byteCount
        let asked = part.map { $0.range.lowerBound..<($0.range.lowerBound + min(count, walkedAhead)) } ?? 0..<0
        var next = asked.isEmpty ? count : 0
        while position < count {
            if position >= next, let part {
                let place = part.range.lowerBound + position
                next = place < asked.upperBound ? part.file.readAhead(at: place, within: asked) - part.range.lowerBound : count
            }
            if !isWhole, count - position < Self.lzma2HeaderSize { break }
            let control = Int(packed.byte(at: position))
            if control == 0 { return (position, true) }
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
            if resets { blocks.append((start + position, unpacked)) }
            position += header + packedSize
            unpacked += unpackedSize
        }
        return (position, false)
    }
}

/// The folder workers: each takes the next segment, reserves its buffers and its decoder memory, decodes it chunk by
/// chunk into its table.
enum FolderWorkers {
    /// A worker's decoders, kept across its segments: a folder's coder graph, and one for independent runs.
    struct Decoders {
        let folder: FolderDecoder
        let block: RunDecoder

        init(_ archive: ArchiveStorage, readsWhole: Bool) {
            folder = FolderDecoder(archive: archive, readsWhole: readsWhole)
            block = RunDecoder(readsWhole: readsWhole)
        }

        /// Frees the coders' memory (a large segment's: it went back with its share of the budget).
        func releaseMemory() {
            folder.releaseMemory()
            block.releaseMemory()
        }
    }

    /// Runs `count` workers over `segments` until they're all decoded (or the pool and budget close). Every segment is
    /// claimed, after cancellation too: a worker fails a segment it won't decode, which wakes its writers.
    @concurrent
    static func run(
        _ archive: ArchiveStorage, segments: [Segment], pool: AsyncSegmentBufferPool, budget: AsyncOrderedByteBudget, count: Int, keptMemory: Int,
        readsWhole: Bool
    ) async {
        await forEachClaimed(segments.count, workers: count, state: { Decoders(archive, readsWhole: readsWhole) }, onCancel: {
            pool.close()
            budget.close()
        }) { index, decoders in
            await decode(segments[index], archive: archive, decoders: decoders, pool: pool, budget: budget, keptMemory: keptMemory)
        }
    }

    private nonisolated(nonsending) static func decode(
        _ segment: Segment, archive: ArchiveStorage, decoders: Decoders, pool: AsyncSegmentBufferPool, budget: AsyncOrderedByteBudget,
        keptMemory: Int
    ) async {
        let table = segment.table
        let chunkCount = segment.chunks.count
        let segmentEnd = table.chunkStarts[segment.chunks.upperBound]
        // Its turn for buffers, then for decoder memory: both in segment order (the same order, so neither waits on a
        // later segment holding the other). A segment that won't decode passes its ticket, or later ones wait forever.
        guard await pool.reserve(segment.index, count: min(chunkCount, pool.maximumReservation)) else {
            budget.pass(segment.index)
            table.fail(segment.chunks, .cancelled)
            return
        }
        defer { pool.finish(segment.index) }
        guard await budget.acquire(segment.index, bytes: segment.memory.total) else {
            table.fail(segment.chunks, .cancelled)
            return
        }
        defer {
            // A large window or model goes with its share of the budget: freed first, so the next share isn't granted
            // while this one is still held.
            if segment.memory.model > keptMemory { decoders.releaseMemory() }
            budget.release(segment.memory.total)
        }
        let stream: any ByteStream
        do throws(SevenZipError) {
            if let packed = segment.block, let format = segment.format {
                let size = segmentEnd - table.chunkStarts[segment.chunks.lowerBound]
                stream = try decoders.block.start(format, archive.parts, packed: packed, size: size)
            } else {
                stream = try decoders.folder.start(table.folder)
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
        umask = Umask.current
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
        let record = PlanRecord()
        // The totals, from the header, before anything is written.
        var expected = ExpectedWork()
        var segmentedLinks = 0
        for entry in archive.entries where !entry.isAnti {
            if let subset = options.subset, subset.membership(of: entry.index) != .selected { continue }
            expected.addEntry(fileBytes: entry.kind == .file ? entry.size : nil)
            if entry.kind == .symbolicLink, entry.folder >= 0, case .segmented = layout.folders[entry.folder] { segmentedLinks += 1 }
        }
        options.disk.progress?.addExpected(expected)
        record.links.reserveCapacity(segmentedLinks)
        // Disk sizes its writers and tables by it, clamped as it starts them, so the source's per-writer slots match.
        let settings = options.disk.scheduled(for: expected)
        let source = SevenZipContentSource(archive: archive, writers: settings.writers, options: options)

        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: { SevenZipError($0) }) {
            (planner: inout Planner<SevenZipContentSource>) async throws(SevenZipError) in
            var extractor = SevenZipExtractor(
                planner: planner, archive: archive, layout: layout, options: options, observer: observer, record: record, source: source,
                unnamed: unnamed
            )
            var failure: SevenZipError?
            do throws(SevenZipError) {
                // The workers decode while the entries are planned (and the writers write).
                try await withBackgroundWork {
                    if let pool = layout.pool, let budget = layout.budget {
                        await FolderWorkers.run(
                            archive, segments: layout.segments, pool: pool, budget: budget, count: layout.decoders,
                            keptMemory: options.keptMemory, readsWhole: options.readsWhole
                        )
                    }
                } stoppingWith: {
                    layout.stop()
                    // Writers waiting for a large model's share give up (`cancelled`) instead of decoding it.
                    source.state.writersBudget.close()
                } _: { () async throws(SevenZipError) in
                    try await extractor.planEntries()
                }
                // The segmented folders' links, now that their folders are decoded.
                try extractor.fillLinks()
            } catch {
                failure = error
            }
            planner = extractor.finish()
            if let failure { throw failure }
        }
        options.decoderMemoryHeld?(max(layout.budget?.largestHeld ?? 0, source.state.writersBudget.largestHeld))

        // Disk's failures (writing, making directories and links), with the source's own errors for what it failed.
        var failures = record.failures
        failures += report.entryFailures(count: archive.entries.count) { index, path, error in
            // A reserved link whose target failed: its own failure is recorded, not Disk's (no target).
            record.failedLinks.contains(index) ? nil : SevenZipExtractionFailure(entry: archive.entries[index], path: path, error: error)
        }
        failures.sort { $0.entry.index < $1.entry.index }
        var summary = SevenZipSummary(failures: failures, report: report)
        // Archive Utility counts a 7z's names decomposed (Disk counted them as planned: as stored).
        summary.report.topLevelNames = record.topLevel.names
        return summary
    }

    // MARK: Planning

    private mutating func planEntries() async throws(SevenZipError) {
        for entry in archive.entries {
            if Task.isCancelled { throw .cancelled }
            // Not selected: not planned, checked, or announced (its chunks, if decoded, went back at layout).
            if let subset = options.subset, subset.membership(of: entry.index) != .selected { continue }
            do throws(SevenZipError) {
                try await plan(entry)
            } catch {
                if options.disk.stops(for: error) { throw error }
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
        let sanitized = try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in
            try path.withOutputRawSpan(overwritingFrom: 0) { output throws(DiskError) in
                try EntryPath.sanitize(nameBytes, into: &output)
            }
        }
        let count = sanitized.count
        guard count > 0 else {
            // A directory named nothing (`.`, `/`) is the destination itself; a file or link would be lost silently.
            guard entry.kind == .directory else { throw .disk(.unsafePath(entry.path)) }
            observer.onEvent?(.skipped(entry))
            return
        }
        if sanitized.adjusted || isUnnamed { observer.onEvent?(.pathAdjusted(entry, path: relativePath(count))) }
        // `from:`: the path borrows the name's bytes, so the closure is given them.
        let entryPath = try rethrowing(as: SevenZipError.init, from: path.span.bytes.extracting(0..<count)) {
            bytes throws(DiskError) in try EntryPath(validating: bytes)
        }
        // Every named entry's, as Archive Utility counts them (dropped duplicates and failures included), after the
        // components Disk strips (an entry with none left isn't made).
        let named = path.span.bytes.extracting(0..<count)
        if let start = EntryPath.strippedStart(of: named, components: options.disk.strippedComponents) {
            record.topLevel.add(named.extracting(droppingFirst: start))
        }
        let tag = entry.index
        var metadata = EntryMetadata(mode: mode(of: entry))
        if options.restoresTimestamps, entry.kind != .symbolicLink || options.restoresLinkTimestamps {
            metadata.times = EntryTimes(modification: entry.modificationTime, creation: entry.creationTime, access: entry.accessTime)
        }

        if entry.kind == .directory {
            observer.onEvent?(.creatingDirectory(entry, path: relativePath(count)))
            _ = try rethrowing(as: SevenZipError.init) { () throws(DiskError) in
                try planner.directory(entryPath, metadata: metadata, tag: tag)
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
                let reservation = try rethrowing(as: SevenZipError.init) { () throws(DiskError) in
                    try planner.reserveSymbolicLink(entryPath, metadata: linkMetadata, tag: tag)
                }
                record.links.append(PlanRecord.Link(entry: entry.index, reservation: reservation))
                return
            }
            let target = try Self.linkTarget(entry, plan: folderPlan(entry), archive: archive, decoder: &linkDecoder)
            observer.onEvent?(.linking(entry, path: relativePath(count), destination: String(decoding: target, as: UTF8.self)))
            _ = try rethrowing(as: SevenZipError.init) { () throws(DiskError) in
                try planner.symbolicLink(entryPath, target: target.span.bytes, metadata: linkMetadata, tag: tag)
            }
            return
        }

        // A file. Names that clean to the same path (`a`, `./a`, `d//a`), or that the volume folds together, are one
        // item: Disk keeps the first or the last, or fails the later (`options.disk.duplicates`).
        observer.onEvent?(.extracting(entry, path: relativePath(count)))
        let contents: SevenZipContentSource.Contents = switch folderPlan(entry) {
        case nil:
            .init(kind: .empty, entry: Int32(entry.index), table: nil, substream: -1, offset: 0)
        case let .stored(offset):
            .init(kind: .stored, entry: Int32(entry.index), table: nil, substream: -1, offset: offset + entry.folderOffset)
        case let .segmented(table):
            .init(kind: .segmented, entry: Int32(entry.index), table: table, substream: Int32(substream), offset: 0)
        case .decoded, .failed, .unneeded:
            .init(kind: .decoded, entry: Int32(entry.index), table: nil, substream: -1, offset: 0)
        }
        _ = try await rethrowingAsync(as: SevenZipError.init) { () throws(DiskError) in
            try await planner.file(entryPath, size: Int(entry.size), contents: contents, metadata: metadata, tag: tag)
        }
    }

    /// A stored or small folder's link target, read now (`decoder` made on the first).
    private static func linkTarget(
        _ entry: SevenZipEntry, plan: FolderPlan?, archive: ArchiveStorage, decoder: inout FolderDecoder?
    ) throws(SevenZipError) -> [UInt8] {
        if case let .stored(offset) = plan {
            let start = offset + entry.folderOffset
            var scratch: RawStorage?
            return archive.parts.withBytes(start..<(start + Int(entry.size)), scratch: &scratch) { [UInt8](copying: $0) }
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
        let mask = options.keepsSpecialBits ? UnixMode.permissionsAndSpecial : UnixMode.permissions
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
            guard let index = table.link(ofSubstream: substream) else { continue }
            switch table.capture(index) {
            case .success:
                let failure: SevenZipError? = try table.withCapture(index) { (bytes: RawSpan) throws(SevenZipError) -> SevenZipError? in
                    // Only now known (its folder was being decoded): its event comes late.
                    if let onEvent = observer.onEvent {
                        onEvent(.linking(entry, path: linkPath(entry), destination: String(decoding: [UInt8](copying: bytes), as: UTF8.self)))
                    }
                    if let crc = entry.crc, CRC32.checksum(bytes) != crc {
                        let error = SevenZipError.crcMismatch("", expected: crc, actual: CRC32.checksum(bytes))
                        return error.named(entry.path, encrypted: archive.blamesPassword(entry.isEncrypted))
                    }
                    // Throws when stopped, or for a target too long with `stopsOnFirstFailure` (Disk recorded it otherwise).
                    try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in
                        try planner.fillSymbolicLink(link.reservation, target: bytes)
                    }
                    return nil
                }
                if let failure { try linkFailed(entry, link, failure) }
            case let .failure(error):
                try linkFailed(entry, link, error.named(entry.path, encrypted: archive.blamesPassword(entry.isEncrypted)))
            }
        }
    }

    /// A reserved link whose target couldn't be read: its failure, thrown or recorded (Disk's own for it, a reservation
    /// without a target, is left out of the summary).
    private func linkFailed(_ entry: SevenZipEntry, _ link: PlanRecord.Link, _ error: SevenZipError) throws(SevenZipError) {
        if options.disk.stops(for: error) { throw error }
        record.failures.append(SevenZipExtractionFailure(entry: entry, path: linkPath(entry), error: error))
        record.failedLinks.insert(link.entry)
    }

    /// A reserved link's cleaned path, made again from its entry when it's shown (planning kept only the entry).
    private func linkPath(_ entry: SevenZipEntry) -> FilePath {
        let name = entry.path.isEmpty ? unnamed : entry.path
        var bytes = [UInt8](repeating: 0, count: name.utf8.count * 2 + 1)
        let sanitized = try? bytes.withOutputRawSpan(overwritingFrom: 0) { output throws(DiskError) in
            try EntryPath.sanitize(name.utf8.span.bytes, into: &output)
        }
        return FilePath(String(decoding: bytes[0..<(sanitized?.count ?? 0)], as: UTF8.self))
    }
}

/// What planning keeps for the end of the extraction: failures planning found, the links whose targets come later, and
/// the archive's top-level names.
final class PlanRecord {
    /// A segmented folder's link: its path claimed, its target given once the folder is decoded.
    struct Link {
        /// The entry (its path is made again from it, only when shown).
        var entry: Int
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
            let byte = path.byte(at: end)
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
