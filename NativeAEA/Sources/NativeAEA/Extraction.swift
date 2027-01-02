import Bytes
public import BytesAsync
import BytesCompressionAsync
public import Disk
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How extracted files are stored.
public enum DiskCompressionMode: Sendable, Hashable {
    /// As the archive asks (`AFT`): APFS-compressed with its codec, as Apple's extractor does, where that saves space on the disk (the
    /// default).
    case archived
    /// Uncompressed files: the fastest to write.
    case none
    /// Every file APFS-compressed with `codec` where that saves space on the disk, whatever the archive asks (Disk's
    /// `StoragePolicy.compressing(_:level:)`).
    /// `level` is zlib's, 1–9 (`nil`: 6); the other codecs have none.
    case compressed(DiskCodec, level: Int? = nil)

    /// The choices offered, from the least work to the smallest on disk (LZ4's files only macOS 27 and later read); each saves more space than
    /// the one before for more CPU time (Xcode 27.3's `.aea`: 73 s and 10.7 GB uncompressed, 82 s and 5.0 GB LZ4, 96 s and 4.3 GB LZBITMAP,
    /// 120 s and 4.0 GB LZFSE, 136 s and 3.9 GB zlib at 6; NativeAEA/RESULTS.md, 2027-01-01). Not among them: LZVN
    /// (slower than LZFSE and larger than LZBITMAP), zlib at 9 (3 s more than 6 for no space), zlib at 1 (LZBITMAP's
    /// time, but larger than LZFSE and slowest to read back, with every zlib level).
    public static let choices: [DiskCompressionMode] = [.none, .compressed(.lz4), .compressed(.lzbitmap), .compressed(.lzfse), .compressed(.zlib)]

    /// How a file is stored, for the `decmpfs` type the archive asks for (`AFT`): with its codec (Disk's
    /// `StoragePolicy.forArchivedType(_:asAppleArchive:)`; a `.xip`'s LZVN forks, which its walker asks for only over 16 KiB, by
    /// `xip --expand`'s rules), or with the codec chosen.
    @inline(__always)
    func storage(_ archived: UInt32?, asAppleArchive: Bool) -> Storage {
        switch self {
        case .none: return .plain
        case .archived:
            guard let archived, let policy = StoragePolicy.forArchivedType(archived, asAppleArchive: asAppleArchive) else { return .plain }
            return .compressed(policy)
        case let .compressed(codec, level):
            return .compressed(.compressing(codec, level: level))
        }
    }
}

extension DiskCompressionMode: RawRepresentable {
    /// `archived`, `none`, a codec's name (`lz4`, `lzbitmap`, `lzfse`, `lzvn`, `zlib`), or zlib with its level (`zlib1` through
    /// `zlib9`).
    public init?(rawValue: String) {
        switch rawValue {
        case "archived": self = .archived
        case "none": self = .none
        case "lzbitmap": self = .compressed(.lzbitmap)
        case "lzfse": self = .compressed(.lzfse)
        case "lz4": self = .compressed(.lz4)
        case "lzvn": self = .compressed(.lzvn)
        case "zlib": self = .compressed(.zlib)
        default:
            guard rawValue.hasPrefix("zlib"), rawValue.utf8.count == 5, let level = Int(rawValue.dropFirst(4)), (1...9).contains(level) else {
                return nil
            }
            self = .compressed(.zlib, level: level)
        }
    }

    public var rawValue: String {
        switch self {
        case .archived: "archived"
        case .none: "none"
        case let .compressed(codec, level):
            switch codec {
            case .lzbitmap: "lzbitmap"
            case .lzfse: "lzfse"
            case .lz4: "lz4"
            case .lzvn: "lzvn"
            case .zlib: level.map { "zlib\($0)" } ?? "zlib"
            }
        }
    }

    /// Every name ``init(rawValue:)`` takes.
    public static var allRawValues: [String] {
        ["archived", "none", "lz4", "lzbitmap", "lzfse", "lzvn", "zlib"] + (1...9).map { "zlib\($0)" }
    }
}

/// Settings for ``AEAArchive/extract(to:options:)``, ``AppleArchiveFile/extract(to:options:)``, and
/// ``XIPArchive/extract(to:options:)``. The tree is written by Disk (`Disk/ARCHITECTURE.md`): these map onto its
/// `ExtractionSettings` and `DestinationOptions`.
public struct AEAExtractionOptions: Sendable {
    /// Options for a machine with `resources`, by default this one: ``read``'s decoders and memory, ``disk``'s widths.
    public init(resources: SystemResources = .current) {
        read = AEAReadOptions(resources: resources)
        disk = ExtractionSettings(resources: resources)
    }

    /// Decoding: decoders, decoder, input, checks.
    public var read: AEAReadOptions
    /// How Disk writes: `writers` (child tasks writing files, and compressing them with
    /// ``DiskCompressionMode/archived``: one per performance core by default), `fileSystemWidth` (writers in file
    /// system calls at once; APFS contends beyond a few, so compression runs outside this limit and the calls inside
    /// it; also the width of the passes after the writers), `progress`, and `collectsTimings` (the writers' time per
    /// kind of work, in ``AEAStatistics/writerWork``).
    ///
    /// `progress` is where the extraction counts entries and bytes as they're written, for an app to poll (a timer
    /// reading `read()`): relaxed per-writer counters, nothing published. The extraction sets its totals. No archive
    /// here lists them up front, so the bytes start as an estimate, the size of the decoded stream the files are in
    /// (headers included, so a little high):
    /// - `.aea`: the payload's raw size from the root header (for a payload that's a `pbz` stream, its compressed size:
    ///   low);
    /// - `.aar`: the file's size (compressed, for `pbz`: low);
    /// - `.xip`: the cpio stream's size from the archive's `Metadata` (else `Content`'s stored size: low).
    ///
    /// Once the walk has read the whole stream, both totals become exact: the entries to make and the bytes of the
    /// files to write (each hard-linked file once). The walk runs ahead of the writers, so that's well before the end.
    /// Entries dropped or replaced as duplicates count done, so the progress still reaches its totals.
    ///
    /// `duplicates` says what happens when two entries are one item on the destination's volume (one path twice, or
    /// names it folds together: case, NFC and NFD). The default, `.keepLast`, is what the command-line tools do: `aa
    /// extract`, bsdtar, and `ditto -x` keep the later entry (`aa` and `ditto` under the first's name, bsdtar and Disk
    /// under the later's). bsdcpio keeps the first without `-u`, as it keeps any existing file; Archive Utility keeps
    /// the first (`.keepFirst`). ``AEAStatistics/duplicatesDropped`` counts what was left out.
    public var disk: ExtractionSettings
    /// How files are stored: compressed as the archive asks, or not.
    public var diskCompression = DiskCompressionMode.archived
    /// With ``DiskCompressionMode/archived``: which files are compressed by `aa extract`'s own rules, so that the bytes on the disk are
    /// its, for tests that compare the two. It compresses tens of thousands of Xcode's small files for no space.
    package var storesAsAppleArchive = false
    /// Whether a compressed file of independent units (`.xz` blocks, lzip members) is written in no order, as they're decoded, wherever it can be: tests'. ``CompressedFile``
    /// chooses otherwise.
    package var prefersPieces = false
    /// What happens to an entry where a file or link already is. Existing directories are reused.
    public var existingItems = ExistingItemPolicy.fail
    /// Restore the archived owner and group (root only).
    public var restoresOwnership = false
    /// Keep setuid, setgid, and sticky bits. On by default, as `aa extract` keeps them; `pkgutil` clears all three from a package's.
    public var keepsSpecialBits = true
    /// Create entries relative to their parent directory's descriptor (each directory opened once) instead of by path
    /// from the destination (Disk's `DirectoryResolution.descriptors`). Off by default: it measured 3% slower on Xcode
    /// (an `open` per directory on the walker's critical path).
    public var relativeToParents = false
    /// For the `FilePath` forms of `extract`: copy the archive file's quarantine attribute onto everything extracted, as
    /// Apple's `aa extract` does (the destination directory too, for an `.aar`). A `.xip` copies none, as `xip --expand`.
    /// The forms that take a `Destination` ignore it: the destination's options say what everything gets (Disk's
    /// `DestinationOptions.quarantine`).
    public var copiesQuarantine = true
    /// Give the destination directory the mode, times, flags, and attributes of the archive's entry for its root (`aa
    /// archive -d DIR` writes one), as Archive Utility does for the folder it makes. Off by default: `aa extract` leaves
    /// the destination as it is.
    public var restoresDestinationMetadata = false
    /// For a `.xip`: give directories the modification times its cpio stream records. Off by default: every directory
    /// keeps the time it was extracted. (Archive Utility and `xip --expand` set them before they write the files, so
    /// only directories holding nothing but directories keep them: 1,877 of Xcode 27.3's 30,068 for Archive Utility,
    /// 1,874 for `xip --expand`. NativeAEA/RESULTS.md, 2026-11-21 and 2026-11-24.)
    public var restoresXIPDirectoryTimes = false
    /// The most an entry's extended attributes and ACL may take together, in bytes: an extraction holds them until the
    /// entry ends, so an entry declaring more is refused at its header (``AEAError/invalidArchive(_:)``), before any of
    /// it is read. The default, 256 MiB, is over what Apple's tools carry (`aa archive` and `aa extract` round-trip an
    /// 80,000,000-byte attribute). Listing and verifying hold none: they take any size.
    ///
    /// A filtered tar extraction (``filter``) also holds no more than this of the `._NAME` attachments given by path to
    /// entries not selected (yet), for the entries selected later and the files made for selected hard links to refused
    /// files: past it, an entry extracted without its attachments is a failure (Disk's `DiskError.refused`, among
    /// ``AEAStatistics/failures``, or thrown once everything else is extracted when the first failure stops the
    /// extraction), and the walk fails (``AEAError/invalidArchive(_:)``) once the paths of those not held take as much.
    public var maximumMetadataByteCount = 256 << 20
    /// For an archive that's one of several extracted as one (a package's payloads), the bytes its caller put in the progress's
    /// totals for it (``StreamArchive/estimatedByteCount``): its exact totals then take their place, the others' staying.
    /// `nil` (the default): the progress is this extraction's alone, its totals set.
    public var countedBytes: Int?
    /// Which entries to extract (`nil`: every entry), asked once per entry, in the walk's order, on the walking task
    /// (Disk's `EntryFilter`). An entry it refuses isn't planned or counted: its data is decoded (the stream has no
    /// index) and passed over, and its `._NAME` AppleDouble attributes go with it. A selected hard link whose file was
    /// refused (a tar link to its path, or an Apple Archive or cpio cluster whose data came under a refused name) is
    /// made after the walk, in a second walk of the archive: as the file, at the link's path, from the refused entry
    /// (its data streamed as any file's, its metadata, extended attributes, and ACL, with the link's own), its other
    /// selected names linked to it. A selected tar link to a refused link is linked to the path that one names.
    /// Folders above a selected entry are made as the planner makes any missing folder; statistics count only what's
    /// extracted.
    ///
    /// Once the filter is complete (``EntryFilter/isComplete``), an Apple Archive (`.aar`, `.aea`) or `.xip` walk stops
    /// after the current entry, as if the stream had ended there (decoding stops; nothing is reported cancelled or
    /// failed), and a second walk stops after its last file; tar and cpio walks read to the end, since a `._NAME` can
    /// come anywhere. So a stopped extraction succeeds on an archive damaged past what it selected, where a whole walk
    /// fails (every byte it gave was checked, as a contents read's), and ``AEAStatistics/duplicatesDropped`` counts only
    /// the duplicates walked. A filtered `.xip` extraction checks the content's SHA-1 only with
    /// ``authenticatesContent``.
    public var filter: any EntryFilter?
    /// With a ``filter``: whether a `.xip`'s content SHA-1 (from its TOC) is still checked, beside the walk (reading the
    /// whole stored content, wherever the walk stops). Off by default: a selection's bytes are vouched for by each pbzx
    /// block's own check, as a contents read's are. Without a filter, ``AEAReadOptions/verifyChecksums`` alone decides.
    public var authenticatesContent = false

    /// ``disk`` scheduled as Disk schedules it (`ExtractionSettings.scheduled(for:maximumWriters:)`: at least one writer,
    /// no more than `pool` has room for (one buffer each, held through a job: with large blocks the buffer budget cuts
    /// them, `AEAReadOptions.bufferBudget`, BytesCompressionAsync's `BlockBufferPool.sizing`) or its expected work
    /// fills, and no more file system lanes than writers).
    func scheduling(for pool: BlockBufferPool) -> ExtractionSettings {
        disk.scheduled(for: nil, maximumWriters: pool.heldBuffers)
    }

    /// Writers that may hold a decoded buffer through a job: what the buffer pool adds for them.
    public var heldBuffers: Int { max(1, disk.writers) }

    /// Disk's settings for the destination: Apple's extractors' (`aa extract`, `xip --expand`).
    func destination(quarantine: Quarantine?, quarantinesDestination: Bool) -> DestinationOptions {
        var options = DestinationOptions()
        options.existingItems = existingItems
        // The archived mode exactly, special bits included, as `aa extract` restores it.
        options.permissions = .exact
        options.keepsSpecialBits = keepsSpecialBits
        options.restoresOwnership = restoresOwnership
        // Devices as root (`aa extract` makes them); otherwise skipped and counted.
        options.allowsDevices = true
        options.quarantine = quarantine
        options.quarantinesDestination = quarantinesDestination
        options.directoryResolution = relativeToParents ? .descriptors : .paths
        return options
    }
}

public extension AEAArchive {
    /// Extracts the archive beneath `destination`, created if needed.
    ///
    /// Runs off the caller's actor, every part of it a child task of the calling task: ``AEAReadOptions/decodeThreads``
    /// decoders fill a fixed pool of buffers, and the calling task walks the stream in order and plans each entry for
    /// Disk's writers (``AEAExtractionOptions/disk``), files as references into the buffers (a file's bytes are
    /// never copied: they go from the decoded segment to `write`, or to the compressor). A file that spans segments is
    /// written in pieces as they arrive. Symbolic links are made last (so no file is written through one), then
    /// directories get their permissions, times, and flags.
    ///
    /// Cancelling the task stops every part promptly, releases the buffers, closes what's open, and throws
    /// ``AEAError/cancelled``; what was extracted until then stays.
    ///
    /// - Returns: Counts and timings.
    /// - Throws: ``AEAError``: a failed check, a malformed stream, an unsafe path, a file system error, or cancellation.
    @concurrent @discardableResult
    func extract(to destination: FilePath, options: AEAExtractionOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let source = try payload(options.read, heldBeyondDecoding: options.heldBuffers)
        // `aa extract` quarantines what's in the destination, not the destination itself, for an `.aea` (Xcode's,
        // compared item by item); for a plain `.aar` it quarantines the destination too.
        let target = try Extractor.open(destination, options: options, archivePath: path, quarantinesDestination: false)
        return try await Extractor.extract(source, into: target, options: options, expectedBytes: rootHeader.rawSize, reader: self)
    }

    /// Extracts the archive into `destination`, a directory the caller opened (a staging directory an app publishes
    /// when it's done): as ``extract(to:options:)``, with the archive's policies (``AEAExtractionOptions``) on a
    /// duplicate of the destination's descriptor (`Destination.reopened(with:)`). Nothing is looked up by path.
    ///
    /// Everything extracted gets the destination's quarantine (its options'), whatever
    /// ``AEAExtractionOptions/copiesQuarantine`` says; the destination directory itself is left as its caller opened it.
    @concurrent @discardableResult
    func extract(into destination: Destination, options: AEAExtractionOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let source = try payload(options.read, heldBeyondDecoding: options.heldBuffers)
        let target = try Extractor.reopen(destination, options: options)
        return try await Extractor.extract(source, into: target, options: options, expectedBytes: rootHeader.rawSize, reader: self)
    }
}

/// An archive whose decoded stream an extraction can walk again: what makes a filtered extraction's hard links whose
/// file was refused (``AEAExtractionOptions/filter``), from that file's entry, in a second walk.
public protocol RewalkableArchive: Sendable {
    /// A new source of the archive's decoded stream (not yet running), as its extraction with `options` makes one.
    ///
    /// - Throws: ``AEAError``: what opening the stream throws.
    func extractionSource(_ options: AEAExtractionOptions) throws(AEAError) -> any ChunkSource
}

extension AEAArchive: RewalkableArchive {
    public func extractionSource(_ options: AEAExtractionOptions) throws(AEAError) -> any ChunkSource {
        try payload(options.read, heldBeyondDecoding: options.heldBuffers)
    }
}

extension AppleArchiveFile: RewalkableArchive {
    public func extractionSource(_ options: AEAExtractionOptions) throws(AEAError) -> any ChunkSource {
        source(options.read, heldBeyondDecoding: options.heldBuffers)
    }
}

extension StreamArchive: RewalkableArchive {
    public func extractionSource(_ options: AEAExtractionOptions) throws(AEAError) -> any ChunkSource {
        source(options.read, heldBeyondDecoding: options.heldBuffers)
    }
}

extension XIPArchive: RewalkableArchive {
    public func extractionSource(_ options: AEAExtractionOptions) throws(AEAError) -> any ChunkSource {
        source(options.read, heldBeyondDecoding: options.heldBuffers)
    }
}

/// The archive format a decoded stream holds.
public enum StreamFormat: Sendable {
    /// Apple Archive (`AA01`/`YAA1` entries): `.aea` and `.aar`.
    case appleArchive
    /// cpio (odc): a `.xip`'s content, extracted as `xip --expand` extracts it.
    case xipCpio
    /// cpio (odc, newc, crc): a `.cpio` or `.cpgz`.
    case cpio
    /// cpio whose files over 8 GB are in members of `memberSize` bytes: a package's `LargeSegmentedPayload`.
    case segmentedCpio(memberSize: Int)
    /// tar (v7, ustar, pax, GNU): a `.tar` or a compressed tar.
    case tar
    /// `ar` (BSD and GNU long names): a `.a` or `.ar`, a `.deb`'s container.
    case ar
    /// An RPM's stripped cpio payload, its metadata in the package's header: walked only through ``StreamArchive``,
    /// which holds the header (``Lister`` and ``Extractor`` given this format alone throw).
    case rpm
    /// tar from a split file (`NAME.tar.001`, …): one that doesn't end with a zero block is missing its last parts.
    case splitTar
}

extension StreamFormat {
    var isXIP: Bool { if case .xipCpio = self { true } else { false } }
    var isTar: Bool {
        switch self {
        case .tar, .splitTar: true
        default: false
        }
    }

    /// Walks `source`'s entries into `sink` with this format's walker. (A package's parts: ``PackageWalk``.)
    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError) {
        // Called directly, and so specialized for each sink: its headers take so few cycles (190) that the calls through `any`
        // would show, and its copies are small (3 to 13 KB).
        if case .appleArchive = self { return try await ArchiveWalker().walk(source, into: &sink) }
        try await walker().walk(source, into: &sink)
    }

    /// This format's walker, to call as `any StreamWalker`. (Not inlined: a caller that could see which one it is would have a
    /// copy of it for its sink.)
    ///
    /// - Parameter files: An RPM's file table.
    @inline(never)
    func walker(files: RPMHeader? = nil) throws(AEAError) -> any StreamWalker {
        switch self {
        case .appleArchive: return ArchiveWalker()
        case .xipCpio: return CpioWalker(policy: .xip)
        case .cpio: return CpioWalker(policy: .archive)
        case let .segmentedCpio(size): return CpioWalker(policy: .segmented(memberSize: size))
        case .tar: return TarStreamWalker()
        case .ar: return ArWalker()
        case .rpm:
            guard let files else { throw .invalidArchive("an RPM payload without its header") }
            return RPMStrippedWalker(header: files)
        case .splitTar: return TarStreamWalker(requiresEnd: true)
        }
    }
}

public enum Extractor {
    /// The destination for the `FilePath` forms: `path` made if needed and opened with the options' policies, and the
    /// archive's quarantine when ``AEAExtractionOptions/copiesQuarantine`` asks.
    ///
    /// - Parameters:
    ///   - archivePath: The archive file, whose quarantine attribute is copied.
    ///   - quarantinesDestination: Whether the destination directory gets it too.
    public static func open(_ path: FilePath, options: AEAExtractionOptions, archivePath: FilePath, quarantinesDestination: Bool) throws(AEAError) -> Destination {
        let quarantine = options.copiesQuarantine ? Quarantine(copyingFrom: archivePath) : nil
        return try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
            try Destination(path, options: options.destination(quarantine: quarantine, quarantinesDestination: quarantinesDestination))
        }
    }

    /// The destination for the forms that take one: the caller's directory with the options' policies and the
    /// caller's quarantine.
    static func reopen(_ destination: Destination, options: AEAExtractionOptions) throws(AEAError) -> Destination {
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
            try destination.reopened(with: options.destination(quarantine: destination.options.quarantine, quarantinesDestination: false))
        }
    }

    /// Extracts the archive stream `source` decodes (not yet running) into `target`.
    ///
    /// The source's decoders run as child tasks while Disk's extraction runs: its writers, and the walk on this task as
    /// its plan, then the passes after the writers (links, deferred metadata, directories).
    ///
    /// - Parameters:
    ///   - format: What the stream holds.
    ///   - target: The destination, opened with ``AEAExtractionOptions``' policies (``open(_:options:archivePath:quarantinesDestination:)``
    ///     or ``reopen(_:options:)``), owned by this call: closed as soon as Disk's extraction returns.
    ///   - expectedBytes: The estimate of the files' bytes the progress (`options.disk.progress`) starts with.
    ///   - reader: The archive `source` decodes, walked again after the walk for selected hard links whose file
    ///     ``AEAExtractionOptions/filter`` refused (without one, an extraction that needs it throws
    ///     ``AEAError/invalidArchive(_:)``).
    public nonisolated(nonsending) static func extract(
        _ source: any ChunkSource, format: StreamFormat = .appleArchive, into target: Destination, options: AEAExtractionOptions,
        expectedBytes: Int = 0, reader: any RewalkableArchive? = nil
    ) async throws(AEAError) -> AEAStatistics {
        try await extract(source, format: format, into: target, options: options, expectedBytes: expectedBytes, reader: reader, package: nil)
    }

    /// ``extract(_:format:into:options:expectedBytes:reader:)``, of a package's data stream: with `package`, what it
    /// adds (a `.deb`'s control files, walked into the same extraction first; an RPM's file table).
    nonisolated(nonsending) static func extract(
        _ source: any ChunkSource, format: StreamFormat, into target: Destination, options: AEAExtractionOptions,
        expectedBytes: Int, reader: any RewalkableArchive?, package: PackageWalk?
    ) async throws(AEAError) -> AEAStatistics {
        let started = MonotonicClock.now
        if options.countedBytes == nil { options.disk.progress?.setExpected(entries: 0, bytes: max(0, expectedBytes)) }
        let outcome: Result<AEAStatistics, AEAError> = await source.withDecoding { _ in
            do throws(AEAError) {
                return try await .success(walkAndExtract(source, format: format, into: target, options: options, reader: reader, package: package))
            } catch {
                return .failure(error)
            }
        }
        // The extraction's own descriptor (opened or reopened for it): its last use was Disk's last pass.
        target.close()
        let unreleasedBuffers = source.pools.reduce(0) { $0 + $1.buffersInUse }
            + (package?.control?.pools.reduce(0) { $0 + $1.buffersInUse } ?? 0)
            + (package?.lateControl?.pools.reduce(0) { $0 + $1.buffersInUse } ?? 0)
        options.read.onEnd?(unreleasedBuffers)
        var statistics = try outcome.get()
        statistics.seconds = MonotonicClock.seconds(since: started)
        statistics.unreleasedBuffers = unreleasedBuffers
        return statistics
    }

    /// A filtered extraction's second walk, on a new source of the same archive: the files of selected hard links whose
    /// file was refused, made from that file's entry (``LateFileSink``) while the first walk's writers go on.
    ///
    /// - Throws: What the walk throws; ``AEAError/invalidArchive(_:)`` if a file's entry isn't found again.
    private nonisolated(nonsending) static func walkAgain(
        _ archive: any RewalkableArchive, format: StreamFormat, files: [FilterState.LateFile], late: LatePool, lateControl: LatePool?,
        options: AEAExtractionOptions,
        compression: inout DiskCompressionCounts, planner: inout Planner<SegmentContents>, walkedEntries: inout Int, package: PackageWalk?
    ) async throws(AEAError) {
        let source = try archive.extractionSource(options)
        // tar's attachments by path came to the late files from the first walk (``ExtractionSink/applyHeldAttachments()``).
        var sink = LateFileSink(
            planner, files: files, late: late, lateControl: lateControl, options: options, diskCompression: compression,
            attachesByPath: !format.isTar
        )
        // A `.deb`'s control archive too, when a refused file is in it (its entries' offsets marked).
        var controlFailure: AEAError?
        if let package, files.contains(where: { $0.refused.headerOffset & PackageWalk.partBit != 0 }) {
            var control = package
            control.control = package.lateControl
            do throws(AEAError) {
                try await control.walkControl(into: &sink, offsetBit: PackageWalk.partBit, prepared: { pool, sink in
                    sink.attach(pool, ofControl: true)
                })
            } catch {
                controlFailure = error
            }
        }
        let failure: AEAError? = controlFailure != nil || sink.isDone ? controlFailure : await source.withDecoding { _ in
            do throws(AEAError) {
                try await source.prepare()
                sink.attach(source.pool)
                if let package {
                    try await package.walkData(source, format: format, into: &sink, offsetBit: 0)
                } else {
                    // (Rare: by the shared walker, not one of its own.)
                    try await format.walker().walk(source, into: &sink)
                }
                return nil
            } catch {
                return error
            }
        }
        source.stop(nil)
        compression = sink.diskCompression
        walkedEntries += sink.walkedEntries
        let isDone = sink.isDone
        planner = sink.finish()
        if let failure { throw failure }
        guard isDone else { throw .invalidArchive("a hard link's file wasn't found walking the archive again") }
    }

    /// The extraction inside the decoding: once the source knows its pool, Disk's extraction with the walk as its plan.
    private nonisolated(nonsending) static func walkAndExtract(
        _ source: any ChunkSource, format: StreamFormat, into destination: Destination, options: AEAExtractionOptions,
        reader: any RewalkableArchive?, package: PackageWalk?
    ) async throws(AEAError) -> AEAStatistics {
        try await source.prepare()
        let pool = source.pool
        let settings = options.scheduling(for: pool)
        var walked = AEAStatistics()
        var compression = DiskCompressionCounts()
        let report: ExtractionReport<Never>
        // With a filter: the pool of the second walk, which makes hard links whose file was refused.
        let late = options.filter != nil ? LatePool() : nil
        // A `.deb`'s control files: the pool they're decoded into, held for the writers.
        let prologue = package?.control == nil ? nil : LatePool()
        let lateControl = package?.lateControl == nil ? nil : LatePool()
        // With a filter: entries made without attachments the walk couldn't hold (``FilterState/heldAttachmentLimit``).
        var attachmentFailures: [EntryFailure<Never>] = []
        do throws(ExtractionError<AEAError, Never>) {
            let contents = SegmentContents(pool: pool, late: late, prologue: prologue, lateControl: lateControl)
            report = try await Extraction.run(into: destination, source: contents, settings: settings) {
                (planner: inout Planner<SegmentContents>) async throws(AEAError) in
                // The sink holds the planner while the walk runs, and hands it back after.
                var sink = ExtractionSink(
                    planner, pool: pool, options: options, keepsDirectoryTimes: !format.isXIP || options.restoresXIPDirectoryTimes,
                    linksByPath: format.isTar
                )
                var failure: AEAError?
                do throws(AEAError) {
                    if let package {
                        if let prologue {
                            try await package.walkControl(into: &sink, offsetBit: PackageWalk.partBit, prepared: { controlPool, sink in
                                prologue.set(controlPool)
                                sink.decodes(into: controlPool, asPrologue: true, contents: contents)
                            })
                            sink.decodes(into: pool, asPrologue: false, contents: contents)
                        }
                        try await package.walkData(source, format: format, into: &sink, offsetBit: 0, reservesControl: true)
                    } else {
                        try await format.walk(source, into: &sink)
                    }
                } catch {
                    failure = error
                }
                // No more chunks are taken: the decoders end (at once after a failure) while the writers finish.
                source.stop(nil)
                var lateFiles: [FilterState.LateFile] = []
                if options.filter != nil {
                    do throws(AEAError) {
                        try sink.applyHeldAttachments()
                    } catch {
                        if failure == nil { failure = error }
                    }
                    attachmentFailures = sink.attachmentFailures()
                    if failure == nil { lateFiles = sink.takeLateFiles() }
                }
                walked = sink.statistics
                compression = sink.diskCompression
                planner = sink.finish(walked: failure == nil)
                if let failure { throw failure }
                if let late, !lateFiles.isEmpty {
                    guard let reader else { throw .invalidArchive("hard links whose file was refused, with no archive to walk again") }
                    try await walkAgain(
                        reader, format: format, files: lateFiles, late: late, lateControl: lateControl, options: options, compression: &compression, planner: &planner,
                        walkedEntries: &walked.walkedEntries, package: package
                    )
                }
            }
        } catch {
            switch error {
            case let .disk(error): throw AEAError(error)
            case let .plan(error): throw error
            // The segments' source can't fail (its contents are decoded and checked before they're planned).
            case let .source(impossible): switch impossible {}
            }
        }
        var statistics = walked
        compression.add(to: &statistics.filesByDiskCompression)
        statistics.specialFiles = report.specialFiles
        statistics.skippedEntries += report.skipped
        statistics.duplicatesDropped = report.duplicatesDropped
        statistics.topLevelNames = report.topLevelNames
        // Recorded as Disk records an entry's failure: thrown once everything else is extracted when the first failure
        // stops the extraction, else listed.
        if options.disk.stopsOnFirstFailure, let first = attachmentFailures.first, case let .disk(error) = first.error { throw AEAError(error) }
        statistics.failures = report.failures + attachmentFailures
        statistics.shortfalls = report.shortfalls
        statistics.phaseSeconds = report.phaseSeconds
        statistics.writerWork = report.writerSeconds
        statistics.writeSeconds = report.writerSeconds.values.reduce(0, +)
        statistics.walkSeconds = report.phaseSeconds[.planning] ?? 0
        statistics.walkWaitForWriters = report.plannerWaitSeconds
        statistics.decodeSeconds = Double(source.counters.busy.load(ordering: .relaxed)) / 1e9
        statistics.readSeconds = Double(source.counters.read.load(ordering: .relaxed)) / 1e9
        statistics.walkWaitForSegments = Double(source.counters.wait.load(ordering: .relaxed)) / 1e9
        statistics.peakSegmentBuffers = pool.peakInUse.load(ordering: .relaxed)
        return statistics
    }
}

// MARK: - Contents

/// Files' contents as Disk's writers get them: ranges of decoded segment buffers, each held by a reference the job
/// owns (the walker retains a buffer for each job that names it; the writer releases it once written).
///
/// A sparse tar file is pieces too, whatever its size (``Contents`` with no buffer for one that's all a hole).
/// A whole file is one range; a small file across a segment boundary is two, written as two `FileOutput.write`s
/// (Disk gathers them in the writer's staging buffer); a large file is a piece per segment (Disk's `PieceSource`),
/// compressed in place over its own consumed bytes, which no one else reads.
public struct SegmentContents: PieceSource, Sendable {
    let pool: BlockBufferPool
    /// A filtered extraction's second walk's pool (``LatePool``), whose buffers ``Contents`` name below -1.
    let late: LatePool?
    /// A `.deb`'s control files' pool, whose buffers ``Contents`` name below those (``prologueBase``).
    let prologue: LatePool?

    /// Where the second pool's buffers start among the names below -1: far past any pool's count.
    static let prologueBase = 1 << 40

    /// The pool of a second walk of the control files, named from twice ``prologueBase``.
    let lateControl: LatePool?

    init(pool: BlockBufferPool, late: LatePool? = nil, prologue: LatePool? = nil, lateControl: LatePool? = nil) {
        self.pool = pool
        self.late = late
        self.prologue = prologue
        self.lateControl = lateControl
    }

    /// The pool and index a buffer below -1 names.
    private func other(_ buffer: Int) -> (pool: BlockBufferPool?, index: Int) {
        let number = -2 - buffer
        if number < Self.prologueBase { return (late?.pool, number) }
        if number < 2 * Self.prologueBase { return (prologue?.pool, number - Self.prologueBase) }
        return (lateControl?.pool, number - 2 * Self.prologueBase)
    }

    /// One or two ranges of buffers: offsets from each buffer's segment base. A buffer below -1 is buffer `-2 - buffer`
    /// of the second walk's pool (``LatePool``): a filtered extraction's files made after the walk.
    public struct Contents: Sendable {
        var buffer = -1
        var offset = 0
        var count = 0
        var secondBuffer = -1
        var secondOffset = 0
        var secondCount = 0
    }

    public func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<Never>) {
        try await rethrowingAsync(as: { EntryError<Never>.disk($0) }) { () async throws(DiskError) in
            if contents.buffer >= 0 {
                // The job's reference keeps the buffer's bytes until `release`, after the write.
                try await output.write(pool.bytes(contents.buffer, at: contents.offset, count: contents.count))
            } else if contents.buffer < -1, case let (pool?, index) = other(contents.buffer) {
                // A buffer of another walk's pool, held the same way.
                try await output.write(pool.bytes(index, at: contents.offset, count: contents.count))
            }
            if contents.secondBuffer >= 0 {
                // Same, for the second buffer.
                try await output.write(pool.bytes(contents.secondBuffer, at: contents.secondOffset, count: contents.secondCount))
            } else if contents.secondBuffer < -1, case let (pool?, index) = other(contents.secondBuffer) {
                try await output.write(pool.bytes(index, at: contents.secondOffset, count: contents.secondCount))
            }
        }
    }

    public func release(_ contents: Contents) {
        if contents.buffer >= 0 {
            pool.release(contents.buffer)
        } else if contents.buffer < -1, case let (pool?, index) = other(contents.buffer) {
            pool.release(index)
        }
        if contents.secondBuffer >= 0 {
            pool.release(contents.secondBuffer)
        } else if contents.secondBuffer < -1, case let (pool?, index) = other(contents.secondBuffer) {
            pool.release(index)
        }
    }

    public func retain(_ contents: Contents) {
        // Pieces only: one range.
        if contents.buffer >= 0 { pool.retain(contents.buffer) } else if case let (pool?, index) = other(contents.buffer) { pool.retain(index) }
    }

    public func withPiece<R>(_ contents: Contents, _ body: (inout MutableRawSpan) throws(DiskError) -> R) throws(DiskError) -> R {
        // A piece's range of its buffer, held by the job until its last release, and read by no one else (the walker
        // reads only past it, and the buffer's next user gets it after the release).
        if contents.buffer >= 0 { return try pool.withMutableBytes(contents.buffer, at: contents.offset, count: contents.count, body) }
        guard case let (pool?, index) = other(contents.buffer) else { throw .refused("a piece of another walk's buffer without its pool") }
        return try pool.withMutableBytes(index, at: contents.offset, count: contents.count, body)
    }
}

/// A filtered extraction's second walk's buffer pool (the walk that makes selected hard links whose file was refused,
/// from that file's entry): set once, when the walk's source is prepared and before any of its buffers is planned, so
/// the writers find it through ``SegmentContents``.
final class LatePool: Sendable {
    private let stored = Mutex<BlockBufferPool?>(nil)

    var pool: BlockBufferPool? { stored.withLock { $0 } }

    func set(_ pool: BlockBufferPool) {
        stored.withLock { $0 = pool }
    }
}

/// A filtered extraction's state (``AEAExtractionOptions/filter``): the walk's answers so far, and what's made after it.
struct FilterState {
    /// A refused file's entry: where its header starts in the decoded stream, and its data's size.
    struct Refused {
        var headerOffset: Int
        /// Its data's size: once its entry ends, all of it (``AAEntryHeader/mayContinue``).
        var size: Int
        /// The size its header gives, by which the second walk knows it again: ``size``, except for a file that went on.
        let headerSize: Int
        /// The bytes stored of it: its size, or a sparse file's without its holes.
        var storedByteCount: Int
    }

    /// A file made after the walk, in a second walk: a refused file's entry (data, metadata, blobs, a `._NAME` given by
    /// its path) at a selected hard link's path.
    struct LateFile {
        var refused: Refused
        var path: [UInt8]
        var tag: Int
        /// The file's other selected names, linked to it.
        var links: [(path: [UInt8], tag: Int)] = []
        /// The links' own blobs (merged into their entries): added to the file, as to the inode the links share. The ACL is the
        /// first link's that has one, for a file without its own; or one given by the file's path, which replaces its own, as
        /// attachments by path do.
        var extendedAttributes: [UInt8] = []
        var accessControlList: [UInt8] = []
        var replacesAccessControlList = false
    }

    let filter: any EntryFilter
    /// Whether later entries can be hard links by path to refused files (tar): only then are refused files' paths kept.
    let linksByPath: Bool
    /// Entries asked about: the next ordinal.
    var ordinal = 0
    /// The next entry's header offset (``ArchiveSink/entryStarts(at:)``); -1 for a cpio hard link's name held until its
    /// data.
    var nextHeaderOffset = -1
    /// The current entry is a selected hard link made after the walk: its late file, for its blobs.
    var currentLate = -1
    /// The current entry is a refused file that may go on past its entry's size: where its data ended so far.
    var continuedEnd: Int?
    /// The current entry's name was selected before (a duplicate): as a late file's link, its blobs aren't added to the
    /// file, since Disk may drop the name (keeping the first) after the file has taken them.
    var currentIsDuplicate = false
    /// The selected entries' paths (normalized), which `._NAME` attachments given by path may reach, and the first
    /// entry's tag at each (for its failure when one was lost).
    var selectedPaths: [[UInt8]: Int] = [:]
    /// tar's attachments given by path to an entry that isn't selected (yet): added after the walk to it if it was
    /// selected, to its late file if it was a refused file that a selected hard link names, or to the selected file a
    /// refused hard link at it names (the inode they'd share) (``applyHeldAttachments()``).
    var heldAttachments: [(path: [UInt8], attributes: [UInt8], accessControlList: [UInt8])] = []
    /// What ``heldAttachments`` take (paths, attributes, ACLs), within ``heldAttachmentLimit``.
    var heldAttachmentBytes = 0
    /// The most held attachments may take together, and then the most the paths of those not held may take
    /// (``AEAExtractionOptions/maximumMetadataByteCount``): a tar of many `._NAME` entries for files it doesn't extract
    /// holds no more.
    let heldAttachmentLimit: Int
    /// The paths of attachments not held (past ``heldAttachmentLimit``), and their bytes: an entry extracted there
    /// lost them (``attachmentLosses``).
    var lostAttachmentPaths: Set<[UInt8]> = []
    var lostAttachmentPathBytes = 0
    /// Entries extracted without attachments given by their path (or their refused file's), which weren't held: each
    /// path (as planned) and tag, for a failure each.
    var attachmentLosses: [(path: [UInt8], tag: Int)] = []
    /// Refused files by path (tar) and by hard-link cluster; refused tar links to anything but a refused file, by the
    /// path they name.
    var refusedFiles: [[UInt8]: Refused] = [:]
    var refusedClusters: [UInt64: Refused] = [:]
    var refusedLinks: [[UInt8]: [UInt8]] = [:]
    /// Files to make after the walk, and which of them each refused entry (by header offset) is.
    var lateFiles: [LateFile] = []
    var lateByHeader: [Int: Int] = [:]
    /// tar: the late files by their first link's path (normalized), for links to that link.
    var latePaths: [[UInt8]: Int] = [:]

    init(filter: any EntryFilter, linksByPath: Bool, heldAttachmentLimit: Int) {
        self.filter = filter
        self.linksByPath = linksByPath
        self.heldAttachmentLimit = heldAttachmentLimit
    }

    /// Holds an attachment given by path to an entry that isn't selected (yet), within ``heldAttachmentLimit``; past
    /// it, keeps only the path (within the limit again), for the failure of an entry extracted there.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` past the limit for the paths too.
    mutating func hold(_ path: [UInt8], attributes: RawSpan, accessControlList: RawSpan) throws(AEAError) {
        let size = path.count &+ attributes.byteCount &+ accessControlList.byteCount
        if size <= heldAttachmentLimit &- heldAttachmentBytes {
            heldAttachmentBytes += size
            heldAttachments.append((path, [UInt8](copying: attributes), [UInt8](copying: accessControlList)))
            return
        }
        guard !lostAttachmentPaths.contains(path) else { return }
        guard path.count <= heldAttachmentLimit &- lostAttachmentPathBytes else {
            throw .invalidArchive(
                "more AppleDouble (`._NAME`) entries for entries not extracted (yet) than a filtered extraction holds: \(heldAttachmentLimit) bytes, and as many of their paths"
            )
        }
        lostAttachmentPathBytes += path.count
        lostAttachmentPaths.insert(path)
    }

    /// A path as Disk names it, for comparing paths: no leading `./` or `/`, no trailing `/`.
    static func normalized(_ path: RawSpan) -> [UInt8] {
        let bytes = [UInt8](copying: path)
        var start = 0, end = bytes.count
        while true {
            if end - start >= 2, bytes[start] == 0x2E, bytes[start + 1] == 0x2F {
                start += 2
            } else if end - start >= 1, bytes[start] == 0x2F {
                start += 1
            } else {
                break
            }
        }
        while end > start, bytes[end - 1] == 0x2F {
            end -= 1
        }
        return start == 0 && end == bytes.count ? bytes : Array(bytes[start..<end])
    }
}

// MARK: - The walker's side

/// Plans the walked entries for Disk: directories, links, and special files from their headers; files as their data
/// arrives (whole, in two ranges, or in pieces); hard links to the first name; blobs (extended attributes, ACLs) added
/// to their entry once it ends.
public struct ExtractionSink: ArchiveSink, ~Copyable {
    private var planner: Planner<SegmentContents>
    /// The pool the current walk's buffers are of.
    private(set) var pool: BlockBufferPool
    /// What releases a buffer by the name its ``SegmentContents/Contents`` gives it, and that name of buffer `n`:
    /// `(n ^ nameMask) &+ nameBase` (`n` itself, except for a `.deb`'s control files).
    private var holder: SegmentContents
    private var nameMask = 0
    private var nameBase = 0
    private let mode: DiskCompressionMode
    private let storesAsAppleArchive: Bool
    private let restoresOwnership: Bool
    private let restoresDestinationMetadata: Bool
    private let stopsOnFirstFailure: Bool
    /// Whether directories get their archived times (not a `.xip`'s, unless asked).
    private let keepsDirectoryTimes: Bool
    private let progress: ExtractionProgress?
    /// ``AEAExtractionOptions/countedBytes``.
    private let countedBytes: Int?
    /// Files up to this size are written whole even when they cross a segment boundary (they span two at most).
    private var smallSpanLimit: Int
    /// The segments' size: every piece of a large file but the first and last is a whole segment.
    private var segmentSize: Int
    /// ``AEAExtractionOptions/maximumMetadataByteCount``: the walker refuses more at the header.
    let maximumMetadataByteCount: Int
    var statistics = AEAStatistics()
    /// Files by on-disk compression, for ``AEAStatistics/filesByDiskCompression`` at the end.
    var diskCompression = DiskCompressionCounts()

    /// The current entry's path, copied from its header: a file's data can arrive after the walker has released the
    /// header's buffer (a header that ends a segment), and planning it copies the path again.
    /// (`PATH_MAX` bytes, the first `pathCount` of them the path; bound to a local constant to plan: its span then
    /// borrows the constant, not the sink, so the planner can be called while it's alive.)
    private var path = [UInt8](repeating: 0, count: Int(PATH_MAX))
    private var pathCount = 0
    private var entry = AAEntryHeader()
    private var tag = 0
    // The current file:
    private var metadata = EntryMetadata()
    private var storage = Storage.plain
    private var attachments = false
    /// Its hard-link cluster, for its first name: the later names link to it.
    private var cluster: UInt64?
    /// A later name of a hard-linked file: its contents aren't written.
    private var skipContents = false
    private var largeFile: LargeFileToken?
    /// A small file whose first range has arrived, waiting for its second (its reference held).
    private var pending: SegmentContents.Contents?
    /// A whole file in one buffer, waiting for the extended attributes after its data (its reference held): planned with
    /// them when the entry ends, so its writer sets them (Disk's `Planner.file`'s `extendedAttributes`).
    ///
    /// One buffer, as `pending`; the walk may hold another beside it (the block before the one it's in), which the smallest
    /// pools have room for: whatever else is out is the writers', and theirs come back without the walk. A file across two
    /// buffers isn't held but planned at once (its attributes are set after the writers): two would be one more than they have.
    private var held: SegmentContents.Contents?
    /// The current entry, to add its blobs to.
    private var token = EntryToken.none
    /// The current entry's blobs, gathered until it ends (a file is planned only when its data arrives, and blobs can
    /// come first): reserved once, at the first blob, from their declared sizes (bounded by ``maximumMetadataByteCount``
    /// at the header), and given back after an entry that took more than 1 MiB.
    private var acceptsBlobs = false
    private var blobs: [UInt8] = []
    /// The current entry's blobs' declared sizes, together: what the walker passes on.
    private var blobByteCount = 0
    private var extendedAttributes = 0..<0
    private var accessControlList = 0..<0
    /// Each hard-link cluster's first name.
    private var hardLinkTargets: [UInt64: EntryToken] = [:]
    /// The exact totals, known once the walk ends: entries to make, bytes to write (saturating: sizes are the
    /// archive's claims).
    private var planned = ExpectedWork()
    /// The last piece so far of a file that may go on past its entry's size (``AAEntryHeader/mayContinue``), and where it goes: planned
    /// once the next piece comes, or the entry ends and it's the last (its reference held; its buffer is the one the walk is in).
    private var lastPiece: (contents: SegmentContents.Contents, fileOffset: Int)?
    /// What such files hold more than their entries say.
    private var continuedBytes = 0
    /// What a filtered extraction keeps (``AEAExtractionOptions/filter``); `nil` without a filter.
    private var filtering: FilterState?

    init(
        _ planner: consuming Planner<SegmentContents>, pool: BlockBufferPool, options: AEAExtractionOptions, keepsDirectoryTimes: Bool,
        linksByPath: Bool = false
    ) {
        if let filter = options.filter {
            filtering = FilterState(filter: filter, linksByPath: linksByPath, heldAttachmentLimit: options.maximumMetadataByteCount)
        }
        self.planner = planner
        self.pool = pool
        holder = SegmentContents(pool: pool)
        mode = options.diskCompression
        storesAsAppleArchive = options.storesAsAppleArchive
        restoresOwnership = options.restoresOwnership
        restoresDestinationMetadata = options.restoresDestinationMetadata
        stopsOnFirstFailure = options.disk.stopsOnFirstFailure
        self.keepsDirectoryTimes = keepsDirectoryTimes
        progress = options.disk.progress
        countedBytes = options.countedBytes
        segmentSize = pool.blockCapacity
        maximumMetadataByteCount = options.maximumMetadataByteCount
        // A batch of chunks (1 MiB, Disk's staging buffer), or a segment if that's smaller.
        smallSpanLimit = min(1 << 20, pool.blockCapacity)
    }

    /// The walk that follows takes its buffers from `pool`: a `.deb`'s control files' (`asPrologue`), or the data's.
    mutating func decodes(into pool: BlockBufferPool, asPrologue: Bool, contents: SegmentContents) {
        self.pool = pool
        holder = contents
        nameMask = asPrologue ? -1 : 0
        nameBase = asPrologue ? -1 - SegmentContents.prologueBase : 0
        segmentSize = pool.blockCapacity
        smallSpanLimit = min(1 << 20, pool.blockCapacity)
    }

    /// Buffer `buffer` of ``pool`` as ``SegmentContents/Contents`` names it.
    @inline(__always)
    private func named(_ buffer: Int) -> Int { (buffer ^ nameMask) &+ nameBase }

    /// The buffers a walk holds while it waits for its next block of up to `blockCapacity` bytes (a source's
    /// `consumerBuffers`): for a listing (`held` 0), the block it read; for an extraction, also the earlier pieces of a
    /// compressed large file that the 64 KiB chunk it's in started in, which the planner keeps until the chunk's end
    /// arrives (Disk's bridges: a chunk spans at most 8 pieces, as pieces under a seventh of a chunk store the file
    /// plain). One for blocks of 64 KiB or more; four for `aea`'s smallest segments (16 KiB), where a pool of three
    /// (one decoder, one writer, no extra buffers) waited forever for a decoder's buffer.
    public static func walkBuffers(held: Int, blockCapacity: Int) -> Int {
        guard held > 0, blockCapacity * 7 >= 65_536 else { return 1 }
        // Pieces a chunk can span when it doesn't start at a piece's start, less the one that ends it (not yet read).
        return min(8, (65_535 + blockCapacity - 1) / blockCapacity + 1) - 1
    }

    /// After the walk: releases what's held for a file that never got its second range, sets the progress's exact
    /// totals if the walk got to the end, and hands the planner back.
    consuming func finish(walked: Bool) -> Planner<SegmentContents> {
        if let pending { holder.release(pending) }
        if let held { holder.release(held) }
        if let lastPiece { holder.release(lastPiece.contents) }
        if walked, let progress {
            let bytes = planned.bytes.addingSaturating(continuedBytes)
            if let countedBytes {
                progress.addExpected(entries: planned.entries, bytes: bytes - countedBytes)
            } else {
                progress.setExpected(entries: planned.entries, bytes: bytes)
            }
        }
        return planner
    }

    static func metadata(_ entry: AAEntryHeader, owner: Bool) -> EntryMetadata {
        EntryMetadata(
            mode: entry.mode.map { $0 & 0o7777 },
            owner: owner ? Owner(user: entry.uid ?? 0, group: entry.gid ?? 0) : nil,
            times: EntryTimes(modification: entry.modificationTime, creation: entry.creationTime),
            flags: entry.flags ?? 0
        )
    }

    mutating func entry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int) throws(AEAError) {
        statistics.entries += 1
        guard let range = entry.path, let type = entry.type else { throw .invalidArchive("an entry without a type or path") }
        let name = header.extracting(range.offset..<(range.offset + range.count))
        guard range.count <= EntryPath.maximumByteCount else {
            throw .unsafePath(String(decoding: name, as: UTF8.self))
        }
        var pathBytes = path.mutableSpan
        pathBytes.copyBytes(from: name, toByteOffset: 0) // Under PATH_MAX (checked above).
        pathCount = range.count
        self.entry = entry
        tag = statistics.entries
        token = .none
        skipContents = false
        cluster = nil
        largeFile = nil
        acceptsBlobs = false
        extendedAttributes = 0..<0
        accessControlList = 0..<0
        var isLate = false
        if filtering != nil {
            statistics.walkedEntries += 1
            switch try filtered(entry, type: type, name: name, header: header) {
            case .plan: break
            case .refused:
                // Not extracted: not counted.
                statistics.entries -= 1
                return
            case .planned: return
            case .late: isLate = true
            }
        }
        let attributesCount = entry.extendedAttributes?.count ?? 0, aclCount = entry.accessControlList?.count ?? 0
        let hasAttributes = attributesCount > 0, hasACL = aclCount > 0
        if hasAttributes { statistics.withExtendedAttributes += 1 }
        if hasACL { statistics.withAccessControlLists += 1 }
        let hasBlobs = hasAttributes || hasACL
        // A large reservation (an 80 MB attribute) isn't kept for the entries after it; this entry's room is reserved
        // once, at its first blob (``metadata(_:_:offset:)``).
        if blobs.capacity > 1 << 20 { blobs = [] } else { blobs.removeAll(keepingCapacity: true) }
        blobByteCount = attributesCount + aclCount
        if isLate {
            // Its blobs go to its late file (``endEntry()``).
            acceptsBlobs = hasBlobs
            return
        }
        if type == .symbolicLink, entry.linkTarget == nil { throw .invalidArchive("a link without a target") }
        let pathStorage = path
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
            let entryPath = try EntryPath(validating: pathStorage.span.bytes.extracting(0..<pathCount))
            switch type {
            case .regularFile where entry.hardLinkTarget != nil:
                // Another name for an earlier entry, by its path: linked after the writers.
                statistics.hardLinks += 1
                let target = entry.hardLinkTarget! // The case's condition.
                try planner.hardLink(entryPath, toPath: EntryPath(validating: header.extracting(target.offset..<(target.offset + target.count))), tag: tag)
                skipContents = true
                planned.addEntry(fileBytes: nil)
            case .regularFile:
                let size = entry.data?.count ?? 0
                statistics.files += 1
                // (Saturating: a sparse file's size is only the archive's word.)
                statistics.fileBytes = statistics.fileBytes.addingSaturating(size)
                diskCompression.count(entry.diskCompression)
                if let id = entry.hardLinkCluster {
                    statistics.hardLinks += 1
                    if let target = hardLinkTargets[id] {
                        // A later name for a file already planned: linked after the writers, its copy of the contents
                        // skipped.
                        skipContents = true
                        try planner.hardLink(entryPath, to: target, tag: tag)
                        planned.addEntry(fileBytes: nil)
                        return
                    }
                    cluster = id
                }
                metadata = Self.metadata(entry, owner: restoresOwnership)
                storage = mode.storage(entry.diskCompression, asAppleArchive: storesAsAppleArchive)
                attachments = hasBlobs
                acceptsBlobs = hasBlobs
                planned.addEntry(fileBytes: UInt64(entry.storedDataByteCount))
            case .directory:
                statistics.directories += 1
                // The destination itself: left as it is (as before Disk; `aa extract` compares the same) unless asked.
                guard pathCount > 0 || restoresDestinationMetadata else { return }
                var metadata = Self.metadata(entry, owner: restoresOwnership)
                if !keepsDirectoryTimes { metadata.times = EntryTimes() }
                token = try planner.directory(entryPath, metadata: metadata, attachments: hasBlobs, tag: tag)
                acceptsBlobs = hasBlobs
                planned.addEntry(fileBytes: nil)
            case .symbolicLink:
                statistics.symbolicLinks += 1
                let target = entry.linkTarget! // Checked above.
                // Within the header, valid for the call (the planner copies it).
                let targetBytes = header.extracting(target.offset..<(target.offset + target.count))
                token = try planner.symbolicLink(entryPath, target: targetBytes, metadata: Self.metadata(entry, owner: restoresOwnership), attachments: hasBlobs, tag: tag)
                acceptsBlobs = hasBlobs
                planned.addEntry(fileBytes: nil)
            case .fifo, .characterDevice, .blockDevice:
                statistics.otherEntries += 1
                let kind: SpecialFileKind = switch type {
                case .fifo: .fifo
                case .characterDevice: .characterDevice(entry.device ?? 0)
                default: .blockDevice(entry.device ?? 0)
                }
                try planner.specialFile(entryPath, kind, metadata: Self.metadata(entry, owner: restoresOwnership), tag: tag)
                planned.addEntry(fileBytes: nil)
            default:
                // Sockets (a bound socket can't be made from an archive), whiteouts, doors, ports, metadata entries.
                statistics.otherEntries += 1
                statistics.skippedEntries += 1
            }
        }
    }

    /// Nothing is planned for it: the walk's failure, thrown if the first stops the extraction, else kept.
    mutating func damagedEntry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int, _ problem: AEAError) throws(AEAError) {
        // Taken as an entry of a kind that's passed over: a filter is asked about it, and it gets its number.
        var passed = entry
        passed.type = .metadata
        passed.data = nil
        let counted = statistics
        try self.entry(passed, header: header, buffer: buffer)
        guard !skipContents else { return }
        skipContents = true
        if stopsOnFirstFailure { throw problem }
        statistics.otherEntries = counted.otherEntries
        statistics.skippedEntries = counted.skippedEntries
        statistics.damagedEntries.append(DamagedEntry(entry, header: header, problem))
    }

    /// A sparse file, whatever its size, is planned as a large file is, and never compressed: opened now, as its first bytes may
    /// be a hole, or all of them.
    nonisolated(nonsending) mutating func sparse(_ map: SparseMap) async throws(AEAError) {
        guard !skipContents else { return }
        let pathStorage = path
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            let file = try await planner.beginSparseFile(
                EntryPath(validating: pathStorage.span.bytes.extracting(0..<pathCount)), map: map, nothing: SegmentContents.Contents(),
                metadata: metadata, attachments: attachments, hardLinked: cluster != nil, tag: tag
            )
            largeFile = file
            token = file.entry
        }
    }

    nonisolated(nonsending) mutating func sparseData(_ bytes: RawSpan, offset: Int, storedOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        guard let largeFile, !skipContents else { return }
        pool.retain(buffer)
        let count = bytes.byteCount
        let contents = SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count)
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            try await planner.piece(contents, of: largeFile, at: storedOffset, count: count)
        }
    }

    /// Whether the current file's extended attributes are all here (or it has none).
    private var hasEveryAttribute: Bool { extendedAttributes.count == entry.extendedAttributes?.count ?? 0 }

    /// Whether the current file, whole in one buffer, waits for the extended attributes that come after its data: not
    /// with an ACL, or more of them than a writer sets (it's finished after the writers anyway).
    private var waitsForAttributes: Bool {
        acceptsBlobs && !hasEveryAttribute && entry.accessControlList?.count ?? 0 == 0
            && entry.extendedAttributes?.count ?? 0 <= ExtendedAttributeBlob.maximumWriterByteCount
    }

    /// Queues the current file, whose contents are `contents` (their references taken: the planner owns them now), with
    /// its extended attributes if they're all here and it has no ACL; else they're added when the entry ends.
    private nonisolated(nonsending) mutating func planFile(size: Int, contents: SegmentContents.Contents) async throws(DiskError) {
        let pathStorage = path
        let entryPath: EntryPath
        do throws(DiskError) {
            entryPath = try EntryPath(validating: pathStorage.span.bytes.extracting(0..<pathCount))
        } catch {
            holder.release(contents)
            throw error
        }
        if attachments, hasEveryAttribute, entry.accessControlList?.count ?? 0 == 0 {
            // Its attributes go with it: nothing is left to add.
            acceptsBlobs = false
            token = try await planner.file(
                entryPath, size: size, contents: contents, metadata: metadata, storage: storage,
                extendedAttributes: blobs.span.bytes.extracting(extendedAttributes), hardLinked: cluster != nil, tag: tag
            )
        } else {
            token = try await planner.file(
                entryPath, size: size, contents: contents, metadata: metadata, storage: storage, attachments: attachments,
                hardLinked: cluster != nil, tag: tag
            )
        }
        if let cluster { hardLinkTargets[cluster] = token }
    }

    nonisolated(nonsending) mutating func data(_ bytes: RawSpan, offset: Int, fileOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        guard entry.type == .regularFile, let data = entry.data else { return }
        guard !skipContents else {
            if filtering?.continuedEnd != nil { filtering!.continuedEnd = fileOffset + bytes.byteCount }
            return
        }
        let size = data.count
        let count = bytes.byteCount
        if var contents = pending {
            // The second range of a small file across a segment boundary.
            pending = nil
            pool.retain(buffer)
            contents.secondBuffer = named(buffer)
            contents.secondOffset = offset
            contents.secondCount = count
            guard fileOffset == contents.count, fileOffset + count == size else {
                holder.release(contents)
                throw .invalidArchive("a small file spans more than two segments")
            }
            try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
                try await planFile(size: size, contents: contents)
            }
            return
        }
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            if fileOffset == 0, count == size, !entry.mayContinue {
                // The whole file in one buffer: one job.
                pool.retain(buffer)
                let contents = SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count)
                if waitsForAttributes {
                    held = contents
                    return
                }
                try await planFile(size: size, contents: contents)
                return
            }
            if fileOffset == 0, size <= smallSpanLimit, !entry.mayContinue {
                // A small file across a segment boundary: one job with two ranges, queued with the second.
                pool.retain(buffer)
                pending = SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count)
                return
            }
            if fileOffset == 0 {
                // A large file: opened now, written a piece per segment as they arrive (pieces compress in parallel).
                let pathStorage = path
                let file = entry.mayContinue ? try await planner.beginStreamedFile(
                    EntryPath(validating: pathStorage.span.bytes.extracting(0..<pathCount)), metadata: metadata, attachments: attachments,
                    hardLinked: cluster != nil, tag: tag
                ) : try await planner.beginLargeFile(
                    EntryPath(validating: pathStorage.span.bytes.extracting(0..<pathCount)), size: size, metadata: metadata, storage: storage,
                    first: bytes, // This piece, in the walker's buffer, for the call.
                    minimumPieceSize: segmentSize, attachments: attachments, hardLinked: cluster != nil, tag: tag
                )
                largeFile = file
                token = file.entry
                if let cluster { hardLinkTargets[cluster] = token }
            }
            guard let largeFile else { return }
            pool.retain(buffer)
            let contents = SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count)
            if entry.mayContinue {
                let earlier = lastPiece
                lastPiece = (contents, fileOffset)
                if let earlier { try await planner.piece(earlier.contents, of: largeFile, at: earlier.fileOffset, count: earlier.contents.count) }
                return
            }
            try await planner.piece(contents, of: largeFile, at: fileOffset, count: count)
        }
    }

    mutating func metadata(_ blob: AAMetadataBlob, _ bytes: RawSpan, offset: Int) throws(AEAError) {
        // Blobs come whole and in order (one finishes before the next starts), so each is one run of `blobs`.
        guard acceptsBlobs else { return }
        // Room for every blob of the entry at once, from their declared sizes (bounded at the header's parse), not grown
        // by doubling: one 80 MB attribute peaked at 380 MB that way.
        if blobs.isEmpty { blobs.reserveCapacity(blobByteCount) }
        let start = blobs.count
        blobs.append(copying: bytes)
        switch blob {
        case .extendedAttributes:
            extendedAttributes = (offset == 0 ? start : extendedAttributes.lowerBound)..<blobs.count
        case .accessControlList:
            accessControlList = (offset == 0 ? start : accessControlList.lowerBound)..<blobs.count
        }
    }

    mutating func attachments(attributes: RawSpan, accessControlList: RawSpan, toPath path: RawSpan) throws(AEAError) {
        // The root's (`._.` with no root entry to merge into): the folder is the extraction's, as Disk leaves it.
        guard path.byteCount > 0 else { return }
        if filtering != nil {
            // Only to a selected entry's path (a refused path may name an existing item): one already walked now, as
            // without a filter; for tar, whose `._NAME` comes before its entry, one not walked yet, or a refused file a
            // selected hard link walked later may name, is held until the walk ends (``applyHeldAttachments()``).
            let normalized = FilterState.normalized(path)
            guard filtering!.selectedPaths[normalized] != nil else {
                if filtering!.linksByPath { try filtering!.hold(normalized, attributes: attributes, accessControlList: accessControlList) }
                return
            }
        }
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
            try planner.addAttachments(attributes: attributes, accessControlList: accessControlList, toPath: EntryPath(validating: path))
        }
    }

    mutating func entryStarts(at offset: Int) {
        if filtering != nil { filtering!.nextHeaderOffset = offset }
    }

    /// The filter's ``EntryFilter/isComplete``: nothing later can be selected (the Apple Archive and `.xip` walks then
    /// stop; what was walked is planned, and ``finish(walked:)`` sets the progress's totals to it).
    var isWalkComplete: Bool {
        filtering?.filter.isComplete ?? false
    }

    /// With a filter: asks it about the entry (its path `name`), and takes what it refuses (its data passed over; a
    /// file's location kept for selected links to it) and selected hard links whose file it refused (made after the
    /// walk from that file's entry, ``takeLateFiles()``).
    private mutating func filtered(_ entry: AAEntryHeader, type: AAEntryType, name: RawSpan, header: RawSpan) throws(AEAError) -> Filtered {
        let size = entry.data?.count ?? 0
        let kind: FilteredEntryKind = switch type {
        // A tar hard link (an earlier path), or a cluster's name without its data, as a contents read calls them.
        case .regularFile: entry.hardLinkTarget != nil || (entry.hardLinkCluster != nil && size == 0) ? .hardLink : .file
        case .directory: .directory
        case .symbolicLink: .symbolicLink
        default: .other
        }
        let headerOffset = filtering!.nextHeaderOffset
        filtering!.nextHeaderOffset = -1
        filtering!.currentLate = -1
        filtering!.continuedEnd = nil
        let ordinal = filtering!.ordinal
        filtering!.ordinal += 1
        let linkTarget = entry.hardLinkTarget.map { FilterState.normalized(header.extracting($0.offset..<($0.offset + $0.count))) }
        // A symbolic link's target as stored (tar, cpio, and Apple Archive walkers all set it in the header's bytes).
        let symbolicLinkTarget: RawSpan? = if kind == .symbolicLink, let range = entry.linkTarget {
            header.extracting(range.offset..<(range.offset + range.count))
        } else {
            nil
        }
        guard filtering!.filter.selects(name, kind: kind, linkTarget: symbolicLinkTarget, ordinal: ordinal) else {
            // Refused: nothing planned, its data and blobs passed over.
            skipContents = true
            guard type == .regularFile else { return .refused }
            if let linkTarget {
                // A refused tar link: selected links to it reach the file it names (a refused file's entry, or the
                // path it names).
                let path = FilterState.normalized(name)
                if let refused = filtering!.refusedFiles[linkTarget] {
                    filtering!.refusedFiles[path] = refused
                } else {
                    filtering!.refusedLinks[path] = filtering!.refusedLinks[linkTarget] ?? linkTarget
                }
            } else if headerOffset >= 0 {
                // A file's entry (empty or not), walked again if a selected link needs it.
                let refused = FilterState.Refused(
                    headerOffset: headerOffset, size: size, headerSize: size, storedByteCount: entry.storedDataByteCount
                )
                if let id = entry.hardLinkCluster {
                    if filtering!.refusedClusters[id] == nil {
                        filtering!.refusedClusters[id] = refused
                        if entry.mayContinue { filtering!.continuedEnd = size }
                    }
                } else if filtering!.linksByPath {
                    filtering!.refusedFiles[FilterState.normalized(name)] = refused
                }
            }
            return .refused
        }
        let selectedPath = FilterState.normalized(name)
        if !filtering!.lostAttachmentPaths.isEmpty, filtering!.lostAttachmentPaths.contains(selectedPath) {
            // An earlier `._NAME` for it that wasn't held.
            filtering!.attachmentLosses.append((selectedPath, tag))
        }
        let isDuplicate = filtering!.selectedPaths[selectedPath] != nil
        if !isDuplicate { filtering!.selectedPaths[selectedPath] = tag }
        filtering!.currentIsDuplicate = isDuplicate
        guard type == .regularFile else { return .plan }
        // A selected hard link whose file was refused: made after the walk, from that file's entry.
        let refused: FilterState.Refused?
        if let linkTarget {
            if let target = filtering!.refusedLinks[linkTarget] {
                // A link to a refused link: to the path that one named.
                statistics.hardLinks += 1
                skipContents = true
                let pathStorage = path
                try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
                    try planner.hardLink(
                        EntryPath(validating: pathStorage.span.bytes.extracting(0..<pathCount)), toPath: EntryPath(validating: target.span.bytes), tag: tag
                    )
                }
                planned.addEntry(fileBytes: nil)
                return .planned
            }
            if let first = filtering!.latePaths[linkTarget] {
                // A link to a selected link made after the walk: linked to that file too (its file isn't planned yet).
                statistics.hardLinks += 1
                skipContents = true
                filtering!.lateFiles[first].links.append(([UInt8](copying: name), tag))
                filtering!.currentLate = first
                planned.addEntry(fileBytes: nil)
                return .late
            }
            refused = filtering!.refusedFiles[linkTarget]
        } else if let id = entry.hardLinkCluster, size == 0, hardLinkTargets[id] == nil {
            refused = filtering!.refusedClusters[id]
        } else {
            refused = nil
        }
        guard let refused else { return .plan }
        skipContents = true
        statistics.hardLinks += 1
        if let first = filtering!.lateByHeader[refused.headerOffset] {
            // Another selected name of it: linked to the first.
            filtering!.lateFiles[first].links.append(([UInt8](copying: name), tag))
            filtering!.currentLate = first
            planned.addEntry(fileBytes: nil)
        } else {
            filtering!.lateByHeader[refused.headerOffset] = filtering!.lateFiles.count
            filtering!.currentLate = filtering!.lateFiles.count
            if filtering!.linksByPath { filtering!.latePaths[FilterState.normalized(name)] = filtering!.lateFiles.count }
            filtering!.lateFiles.append(FilterState.LateFile(refused: refused, path: [UInt8](copying: name), tag: tag))
            statistics.files += 1
            statistics.fileBytes = statistics.fileBytes.addingSaturating(refused.size)
            planned.addEntry(fileBytes: UInt64(refused.storedByteCount))
        }
        return .late
    }

    /// What ``filtered(_:type:name:header:)`` did with an entry.
    private enum Filtered {
        /// Selected: planned as usual.
        case plan
        /// Refused.
        case refused
        /// Selected and planned already (a link to a refused link's target).
        case planned
        /// A selected hard link made after the walk: its blobs go to its late file.
        case late
    }

    /// With a filter, once the walk ends (or fails, as attachments planned without a filter stay planned): tar's held
    /// `._NAME` attachments, added to the paths that were selected, and to the late files of refused files they name
    /// (by the file's path or a refused link's to it: the inode the full extraction gives them), after the file's own
    /// blobs and its links', as the full extraction adds attachments by path after the files. Attachments not held
    /// whose refused file has a late file become that file's loss (``attachmentLosses``).
    ///
    /// - Throws: What planning throws.
    mutating func applyHeldAttachments() throws(AEAError) {
        guard filtering != nil else { return }
        let held = filtering!.heldAttachments
        filtering!.heldAttachments = []
        filtering!.heldAttachmentBytes = 0
        for item in held {
            // To the selected entry at its path, else (a refused tar link's path) to the selected entry the link
            // shares an inode with, as the whole extraction's `._NAME` reaches the link's inode.
            if let path = selectedPath(at: item.path) {
                try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
                    try planner.addAttachments(
                        attributes: item.attributes.span.bytes, accessControlList: item.accessControlList.span.bytes, toPath: EntryPath(validating: path.span.bytes)
                    )
                }
            } else if let late = lateFile(refusedAt: item.path) {
                filtering!.lateFiles[late].extendedAttributes.append(contentsOf: item.attributes)
                if !item.accessControlList.isEmpty {
                    filtering!.lateFiles[late].accessControlList = item.accessControlList
                    filtering!.lateFiles[late].replacesAccessControlList = true
                }
            }
        }
        var lost = Set<Int>()
        for path in filtering!.lostAttachmentPaths {
            if filtering!.selectedPaths[path] == nil, let target = selectedPath(at: path), let tag = filtering!.selectedPaths[target] {
                // A refused link's, lost: the selected entry it shares an inode with went without it.
                filtering!.attachmentLosses.append((target, tag))
                continue
            }
            guard let late = lateFile(refusedAt: path), lost.insert(late).inserted else { continue }
            filtering!.attachmentLosses.append((filtering!.lateFiles[late].path, filtering!.lateFiles[late].tag))
        }
        filtering!.lostAttachmentPaths = []
    }

    /// The selected entry's path an attachment given by `path` reaches: `path` itself if it's selected, or, for a
    /// refused tar hard link, the selected path its links lead to (``FilterState/refusedLinks``); else `nil`.
    private func selectedPath(at path: [UInt8]) -> [UInt8]? {
        if filtering!.selectedPaths[path] != nil { return path }
        guard let target = filtering!.refusedLinks[path], filtering!.selectedPaths[target] != nil else { return nil }
        return target
    }

    /// The late file made of the refused file at `path` (its own, or a refused link's to it), if a selected link made one.
    private func lateFile(refusedAt path: [UInt8]) -> Int? {
        guard let refused = filtering!.refusedFiles[path] else { return nil }
        return filtering!.lateByHeader[refused.headerOffset]
    }

    /// With a filter, after ``applyHeldAttachments()``: the entries extracted without the attachments their `._NAME`
    /// gave them, which the walk didn't hold (past ``AEAExtractionOptions/maximumMetadataByteCount``), as failures.
    func attachmentFailures() -> [EntryFailure<Never>] {
        guard let filtering else { return [] }
        let limit = filtering.heldAttachmentLimit
        // One failure per entry (a late file can lose its file's `._NAME` and its link's).
        var tags = Set<Int>()
        return filtering.attachmentLosses.filter { tags.insert($0.tag).inserted }.sorted { $0.tag < $1.tag }.map { loss in
            let path = String(decoding: loss.path, as: UTF8.self)
            return EntryFailure(
                path: path, tag: loss.tag,
                error: .disk(.refused("the extended attributes and ACL of an AppleDouble (`._NAME`) entry held past \(limit) bytes, for \(path)"))
            )
        }
    }

    /// With a filter, after the walk: the files to make in a second walk (selected hard links whose file was refused),
    /// in archive order.
    mutating func takeLateFiles() -> [FilterState.LateFile] {
        guard filtering != nil else { return [] }
        let files = filtering!.lateFiles
        filtering = nil
        return files.sorted { $0.refused.headerOffset < $1.refused.headerOffset }
    }

    nonisolated(nonsending) mutating func endEntry() async throws(AEAError) {
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            if entry.type == .regularFile, !skipContents, (entry.data?.count ?? 0) == 0, !entry.isSparse {
                // An empty file: no data callbacks came.
                try await planFile(size: 0, contents: SegmentContents.Contents())
            }
            if let contents = held {
                // A file that waited for its attributes.
                held = nil
                try await planFile(size: contents.count, contents: contents)
            }
            if let last = lastPiece, let largeFile {
                lastPiece = nil
                let more = last.fileOffset + last.contents.count - (entry.data?.count ?? 0)
                statistics.fileBytes += more
                continuedBytes = continuedBytes.addingSaturating(more)
                try await planner.piece(last.contents, of: largeFile, at: last.fileOffset, count: last.contents.count, isLast: true)
            }
            if let end = filtering?.continuedEnd, let id = entry.hardLinkCluster {
                // A refused file that may have gone on: its whole size, before a later name can ask for it.
                filtering!.continuedEnd = nil
                filtering!.refusedClusters[id]!.size = end
                filtering!.refusedClusters[id]!.storedByteCount = end
            }
            if filtering != nil, filtering!.currentLate >= 0 {
                // A selected hard link made after the walk: its own blobs go to its file.
                let late = filtering!.currentLate
                filtering!.currentLate = -1
                if acceptsBlobs, !blobs.isEmpty, !filtering!.currentIsDuplicate {
                    filtering!.lateFiles[late].extendedAttributes.append(contentsOf: blobs[extendedAttributes])
                    // An ACL is the whole of one: two lists together would give the file each entry twice.
                    if filtering!.lateFiles[late].accessControlList.isEmpty { filtering!.lateFiles[late].accessControlList = Array(blobs[accessControlList]) }
                }
                return
            }
            guard acceptsBlobs, token != EntryToken.none, !blobs.isEmpty else { return }
            if !extendedAttributes.isEmpty { try planner.addExtendedAttributes(blobs.span.bytes.extracting(extendedAttributes), to: token) }
            if !accessControlList.isEmpty { try planner.addAccessControlList(blobs.span.bytes.extracting(accessControlList), to: token) }
        }
    }
}

/// A filtered extraction's second walk: makes the files of selected hard links whose file was refused, each from that
/// file's entry (found by its header's offset in the decoded stream) at the first link's path, with the entry's
/// metadata, storage, and blobs (and a `._NAME` given by its path, and the links' own blobs), its pieces planned as the
/// first walk plans a file's (memory is what an extraction's walk holds); its other selected names linked to it. Every
/// other entry is passed over, and the walk stops after the last file.
struct LateFileSink: ArchiveSink, ~Copyable {
    private var planner: Planner<SegmentContents>
    private let files: [FilterState.LateFile]
    private let byHeader: [Int: Int]
    private let late: LatePool
    private let lateControl: LatePool?
    private var pool: BlockBufferPool?
    /// Where this walk's buffers' names start (``SegmentContents``).
    private var nameBase = 0
    private let mode: DiskCompressionMode
    private let storesAsAppleArchive: Bool
    private let restoresOwnership: Bool
    let maximumMetadataByteCount: Int
    var diskCompression: DiskCompressionCounts
    /// Files made so far: the walk stops once it's all of them.
    private(set) var made = 0
    /// Entries this walk read (``AEAStatistics/walkedEntries``).
    private(set) var walkedEntries = 0
    private var nextHeaderOffset = -1
    // The current file (-1: an entry passed over):
    private var current = -1
    private var metadata = EntryMetadata()
    private var storage = Storage.plain
    private var largeFile: LargeFileToken?
    private var isSparse = false
    /// It may be in several members (``AAEntryHeader/mayContinue``): in more than two ranges, whatever its size.
    private var isContinued = false
    private var pending: SegmentContents.Contents?
    private var token = EntryToken.none
    private var blobs: [UInt8] = []
    private var extendedAttributes = 0..<0
    private var accessControlList = 0..<0
    /// Each file's own (refused) path, normalized, and its index: for a `._NAME` given by path after it.
    private var byPath: [[UInt8]: Int] = [:]
    private var tokens: [EntryToken]
    /// Whether a `._NAME` given by path after a file made here is added to it (cpio): tar's, before or after, came with
    /// the late file from the first walk.
    private let attachesByPath: Bool

    init(
        _ planner: consuming Planner<SegmentContents>, files: [FilterState.LateFile], late: LatePool, lateControl: LatePool?,
        options: AEAExtractionOptions, diskCompression: DiskCompressionCounts, attachesByPath: Bool
    ) {
        self.lateControl = lateControl
        self.attachesByPath = attachesByPath
        self.planner = planner
        self.files = files
        var byHeader: [Int: Int] = [:]
        for (index, file) in files.enumerated() {
            byHeader[file.refused.headerOffset] = index
        }
        self.byHeader = byHeader
        self.late = late
        mode = options.diskCompression
        storesAsAppleArchive = options.storesAsAppleArchive
        restoresOwnership = options.restoresOwnership
        maximumMetadataByteCount = options.maximumMetadataByteCount
        self.diskCompression = diskCompression
        tokens = [EntryToken](repeating: .none, count: files.count)
    }

    /// Whether every file was found and planned.
    var isDone: Bool { made == files.count }

    /// After the last file's entry ends: the Apple Archive and `.xip` walks stop there (tar and other cpio walks read on,
    /// for a `._NAME` after it).
    var isWalkComplete: Bool { isDone }

    /// The walk's pool, once its source is prepared: its buffers are named to the writers through ``LatePool``.
    mutating func attach(_ pool: BlockBufferPool, ofControl: Bool = false) {
        self.pool = pool
        if ofControl { lateControl!.set(pool) } else { late.set(pool) }
        nameBase = ofControl ? 2 * SegmentContents.prologueBase : 0
    }

    /// What releases a buffer by its name (a second walk's names never reach `pool` itself).
    private var holder: SegmentContents { SegmentContents(pool: pool!, late: late, lateControl: lateControl) }

    /// After the walk: releases what's held for a file that never got its second range, and hands the planner back.
    consuming func finish() -> Planner<SegmentContents> {
        if let pending { holder.release(pending) }
        return planner
    }

    /// A buffer of this walk's pool, as ``SegmentContents/Contents`` names it.
    private func named(_ buffer: Int) -> Int { -2 - nameBase - buffer }

    mutating func entryStarts(at offset: Int) {
        nextHeaderOffset = offset
    }

    mutating func entry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int) throws(AEAError) {
        let offset = nextHeaderOffset
        nextHeaderOffset = -1
        current = -1
        walkedEntries += 1
        guard let index = byHeader[offset] else { return }
        let file = files[index]
        guard entry.type == .regularFile, (entry.data?.count ?? 0) == file.refused.headerSize, let range = entry.path else {
            throw .invalidArchive("a hard link's file walked again is another entry")
        }
        current = index
        metadata = ExtractionSink.metadata(entry, owner: restoresOwnership)
        // A file in several members is stored plain, as the first walk stores one: its pieces end where the members do.
        isContinued = entry.mayContinue
        storage = isContinued ? .plain : mode.storage(entry.diskCompression, asAppleArchive: storesAsAppleArchive)
        diskCompression.count(entry.diskCompression)
        largeFile = nil
        token = .none
        extendedAttributes = 0..<0
        accessControlList = 0..<0
        if blobs.capacity > 1 << 20 { blobs = [] } else { blobs.removeAll(keepingCapacity: true) }
        blobs.reserveCapacity((entry.extendedAttributes?.count ?? 0) + (entry.accessControlList?.count ?? 0))
        byPath[FilterState.normalized(header.extracting(range.offset..<(range.offset + range.count)))] = index
        isSparse = entry.isSparse
    }

    /// None is made here: the first walk said it.
    mutating func damagedEntry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int, _ problem: AEAError) throws(AEAError) {
        nextHeaderOffset = -1
        current = -1
    }

    /// As the first walk plans one (``ExtractionSink``).
    nonisolated(nonsending) mutating func sparse(_ map: SparseMap) async throws(AEAError) {
        guard current >= 0 else { return }
        let file = files[current]
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            let large = try await planner.beginSparseFile(
                EntryPath(validating: file.path.span.bytes), map: map, nothing: SegmentContents.Contents(), metadata: metadata, attachments: true,
                hardLinked: !file.links.isEmpty, tag: file.tag
            )
            largeFile = large
            token = large.entry
        }
    }

    nonisolated(nonsending) mutating func sparseData(_ bytes: RawSpan, offset: Int, storedOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        guard current >= 0, let pool, let largeFile else { return }
        pool.retain(buffer)
        let count = bytes.byteCount
        let contents = SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count)
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            try await planner.piece(contents, of: largeFile, at: storedOffset, count: count)
        }
    }

    /// Queues the current file (with attachments: its blobs, its links', or a `._NAME` after it, which only the rest of
    /// the walk tells).
    private nonisolated(nonsending) mutating func planFile(size: Int, contents: SegmentContents.Contents) async throws(DiskError) {
        let file = files[current]
        let entryPath: EntryPath
        do throws(DiskError) {
            entryPath = try EntryPath(validating: file.path.span.bytes)
        } catch {
            holder.release(contents)
            throw error
        }
        token = try await planner.file(
            entryPath, size: size, contents: contents, metadata: metadata, storage: storage, attachments: true, hardLinked: !file.links.isEmpty,
            tag: file.tag
        )
    }

    nonisolated(nonsending) mutating func data(_ bytes: RawSpan, offset: Int, fileOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        guard current >= 0, let pool else { return }
        let size = files[current].refused.size
        let count = bytes.byteCount
        let smallSpanLimit = min(1 << 20, pool.blockCapacity)
        if var contents = pending {
            // The second range of a small file across a segment boundary.
            pending = nil
            pool.retain(buffer)
            contents.secondBuffer = named(buffer)
            contents.secondOffset = offset
            contents.secondCount = count
            guard fileOffset == contents.count, fileOffset + count == size else {
                holder.release(contents)
                throw .invalidArchive("a small file spans more than two segments")
            }
            try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
                try await planFile(size: size, contents: contents)
            }
            return
        }
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            if fileOffset == 0, count == size {
                pool.retain(buffer)
                try await planFile(size: size, contents: SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count))
                return
            }
            if fileOffset == 0, size <= smallSpanLimit, !isContinued {
                pool.retain(buffer)
                pending = SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count)
                return
            }
            if fileOffset == 0 {
                let file = files[current]
                let large = try await planner.beginLargeFile(
                    EntryPath(validating: file.path.span.bytes), size: size, metadata: metadata, storage: storage,
                    first: bytes, // This piece, in the walker's buffer, for the call.
                    minimumPieceSize: pool.blockCapacity, attachments: true, hardLinked: !file.links.isEmpty, tag: file.tag
                )
                largeFile = large
                token = large.entry
            }
            guard let largeFile else { return }
            pool.retain(buffer)
            try await planner.piece(
                SegmentContents.Contents(buffer: named(buffer), offset: offset, count: count), of: largeFile, at: fileOffset, count: count
            )
        }
    }

    mutating func metadata(_ blob: AAMetadataBlob, _ bytes: RawSpan, offset: Int) throws(AEAError) {
        guard current >= 0 else { return }
        let start = blobs.count
        blobs.append(copying: bytes)
        switch blob {
        case .extendedAttributes:
            extendedAttributes = (offset == 0 ? start : extendedAttributes.lowerBound)..<blobs.count
        case .accessControlList:
            accessControlList = (offset == 0 ? start : accessControlList.lowerBound)..<blobs.count
        }
    }

    mutating func attachments(attributes: RawSpan, accessControlList: RawSpan, toPath path: RawSpan) throws(AEAError) {
        // A `._NAME` given by path after a file made here (ditto's cpio): to that file.
        guard attachesByPath, let index = byPath[FilterState.normalized(path)], tokens[index] != .none else { return }
        let token = tokens[index]
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
            if attributes.byteCount > 0 { try planner.addExtendedAttributes(attributes, to: token) }
            if accessControlList.byteCount > 0 { try planner.addAccessControlList(accessControlList, to: token) }
        }
    }

    nonisolated(nonsending) mutating func endEntry() async throws(AEAError) {
        guard current >= 0 else { return }
        let index = current
        let file = files[index]
        try await rethrowingAsync(as: { AEAError($0) }) { () async throws(DiskError) in
            if file.refused.size == 0, !isSparse { try await planFile(size: 0, contents: SegmentContents.Contents()) }
            guard token != .none else { return }
            if !extendedAttributes.isEmpty { try planner.addExtendedAttributes(blobs.span.bytes.extracting(extendedAttributes), to: token) }
            if !file.extendedAttributes.isEmpty { try planner.addExtendedAttributes(file.extendedAttributes.span.bytes, to: token) }
            // One ACL: a second would be added to it (``Planner/addAccessControlList(_:to:)`` takes one in parts).
            if !accessControlList.isEmpty, !file.replacesAccessControlList {
                try planner.addAccessControlList(blobs.span.bytes.extracting(accessControlList), to: token)
            } else if !file.accessControlList.isEmpty {
                try planner.addAccessControlList(file.accessControlList.span.bytes, to: token)
            }
            for link in file.links {
                try planner.hardLink(EntryPath(validating: link.path.span.bytes), to: token, tag: link.tag)
            }
        }
        tokens[index] = token
        current = -1
        made += 1
    }
}
