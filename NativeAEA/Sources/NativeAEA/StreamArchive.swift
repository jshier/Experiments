public import BytesCompression
import BytesCompressionAsync
public import Disk

/// A tar or cpio archive, plain or inside a compressed stream (`.tar`, `.tar.gz`/`.tgz`, `.tar.bz2`, `.tar.xz`,
/// `.tar.zst`, `.cpio`, `.cpgz`, …), an `ar` archive (`.a`, `.ar`), or an RPM package (its payload, a compressed cpio
/// at a range of the file): walked by NativeAEA's walkers into Disk's extraction, as `.aar` files and `.xip` contents
/// are, so planning, pieces, hard links, extended attributes, progress, and cancellation are theirs.
public final class StreamArchive: Sendable {
    /// What the stream holds.
    public enum Kind: Sendable, Hashable {
        case tar, cpio, ar
    }

    public let path: FilePath
    public let kind: Kind
    /// The compression around the archive, or `nil` for a plain one.
    public let compression: DecompressionFormat?
    /// The file's size.
    public let size: Int
    let file: InputFile
    /// The archive's bytes in the file: all of it, except a package's (an RPM's payload, a `.deb`'s members).
    let range: Range<Int>
    /// Where the compressed stream starts in the file (after `.lzma`'s header), or ``range``'s start.
    private let streamStart: Int
    /// An RPM package's headers: `nil` for every other archive.
    let rpm: RPMPackageInfo?
    /// The `pbz` stream around a package's payload (``compression`` is `nil` then: its blocks aren't one compressed stream).
    let blocks: PBZStream?
    /// For a payload whose files over 8 GB are cut into members, those members' size.
    private let memberSize: Int?
    /// The checksum the container gives the archive's stored bytes, checked beside their decoding.
    let checksum: RangeChecksum?
    let damaged = DamagedEntries()
    /// The entries whose data can't be read (``DamagedEntry``) that reads and listings of the contents have met so far.
    public var damagedEntries: [DamagedEntry] { damaged.all }
    /// Whether ``close()`` closes the file (not for a `.deb`'s parts, which share the package's).
    private let ownsFile: Bool

    /// The bytes per block a plain archive is read in, and a compressed one decoded into, by default.
    static let defaultBlockSize = 1 << 20
    /// The bytes per block this archive is read in (or decoded into).
    let blockSize: Int

    /// Whether this is an RPM package.
    public var isRPM: Bool { rpm != nil }

    /// Whether this is an RPM package whose header no digest covers: nothing says its names, modes, and links (and the
    /// payload's own digest) are as built.
    public var isHeaderUnvouched: Bool { rpm.map { !$0.vouchesForHeader } ?? false }

    /// Whether this is an RPM package whose payload no digest covers: verifying it only decodes and parses.
    public var isPayloadUnvouched: Bool { rpm.map { !$0.vouchesForPayload } ?? false }

    /// Opens `path`: a compressed stream (by its magic, or `.lzma`'s extension) or a plain file, holding a tar or cpio
    /// archive (by its first 512 decoded bytes); an `ar` archive; or an RPM package.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` when the file (decoded) is none of these,
    ///   ``AEAError/unsupportedArchive(_:)`` for a thin `ar` archive or a newer package format.
    public convenience init(path: FilePath) throws(AEAError) {
        try self.init(path: path, blockSize: Self.defaultBlockSize)
    }

    /// Opens `path`, read in blocks of `blockSize` bytes: for tests that put headers across blocks' ends (the walkers
    /// carry a header cut by a block's end into the next one), at any place.
    ///
    /// - Parameter blockSize: The bytes per block, at least 1 (and with the walkers' carries, at most the carry region's
    ///   65,536 bytes less than a pool buffer: any size up to the default).
    package convenience init(path: FilePath, blockSize: Int) throws(AEAError) {
        try self.init(file: AEAArchive.open(path), path: path, blockSize: blockSize)
    }

    /// ``init(path:)`` for a file the caller opened (a split one's parts, `InputFile(parts:)`), named `path`: its extension
    /// says what its bytes don't. The archive's to close from here on, also when this throws.
    public convenience init(file: InputFile, path: FilePath) throws(AEAError) {
        try self.init(file: file, path: path, blockSize: Self.defaultBlockSize)
    }

    private init(file: InputFile, path: FilePath, blockSize: Int) throws(AEAError) {
        precondition(blockSize >= 1 && blockSize <= Self.defaultBlockSize, "A block size from 1 byte to 1 MiB")
        self.blockSize = blockSize
        // Closed by `close()`, or here if `init` throws.
        do throws(AEAError) {
            let head = try AEAArchive.read(file, at: 0, count: min(file.count, 512))
            // A plain tar first: its first member's name can spell a compressed format's magic (`bvx2…`, `BZh9…`).
            let isTar = Tar.startsAnArchive(head.span.bytes)
            if !isTar, head.span.bytes.hasPrefix(Ar.magic) {
                (kind, compression, range, streamStart, rpm) = (.ar, nil, 0..<file.count, 0, nil)
            } else if !isTar, head.span.bytes.hasPrefix(Ar.thinMagic) {
                throw .unsupportedArchive("a thin ar archive (its members are other files)")
            } else if !isTar, head.span.bytes.hasPrefix(RPMPackageInfo.magic) {
                let info = try RPMPackageInfo(file)
                let (format, start) = try Self.compression(of: file, range: info.payload, extension: info.payloadCompressor == Array("lzma".utf8) ? "lzma" : nil)
                (kind, compression, range, streamStart, rpm) = (.cpio, format, info.payload, start, info)
            } else {
                let first: [UInt8]
                if !isTar, let (format, start) = try? CompressedFile.format(of: Array(head.prefix(16)), pathExtension: path.extension) {
                    compression = format
                    streamStart = start
                    // The same open file, which stays this archive's: not closed with it.
                    first = try CompressedFile(file: file, path: path).decodedPrefix(512)
                } else {
                    compression = nil
                    streamStart = 0
                    first = head
                }
                guard let found = Self.kind(of: first) else { throw .invalidArchive("not a tar, cpio, or ar archive") }
                (kind, range, rpm) = (found, 0..<file.count, nil)
            }
        } catch {
            file.close()
            throw error
        }
        self.file = file
        ownsFile = true
        self.path = path
        size = file.count
        blocks = nil
        memberSize = nil
        checksum = nil
    }

    /// A part of a package: the archive at `range` of the package's open file, of a `kind` the container names.
    package init(
        part file: InputFile, path: FilePath, range: Range<Int>, kind: Kind, extension ext: String?, blockSize: Int = defaultBlockSize
    ) throws(AEAError) {
        (compression, streamStart) = try Self.compression(of: file, range: range, extension: ext)
        self.file = file
        ownsFile = false
        self.path = path
        self.range = range
        self.kind = kind
        rpm = nil
        size = file.count
        self.blockSize = blockSize
        blocks = nil
        memberSize = nil
        checksum = nil
    }

    /// An installer package's payload or scripts at `range` of the package's open file: a cpio, plain, compressed, or in `pbz`
    /// blocks, by its first bytes.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for bytes that start none of these.
    ///
    /// - Parameter memberSize: For a `LargeSegmentedPayload`, the size of the members a large file is cut into.
    init(payload file: InputFile, path: FilePath, range: Range<Int>, checksum: RangeChecksum?, memberSize: Int?) throws(AEAError) {
        self.memberSize = memberSize
        let head = try AEAArchive.read(file, at: range.lowerBound, count: min(range.count, PBZ.headerSize))
        blocks = try PBZStream(head.span.bytes)
        (compression, streamStart) = blocks == nil ? try Self.compression(of: file, range: range, extension: nil) : (nil, range.lowerBound)
        self.file = file
        ownsFile = false
        self.path = path
        self.range = range
        kind = .cpio
        rpm = nil
        size = file.count
        blockSize = blocks?.blockSize ?? Self.defaultBlockSize
        self.checksum = checksum
    }

    /// What it is, for `info`: a cpio, how it's compressed, and its stored size.
    public var formDescription: String {
        let form = blocks.map { "in \($0.compression) blocks of \($0.blockSize) bytes" } ?? compression.map { "compressed: \($0)" } ?? "uncompressed"
        return "\(kind) \(form), \(range.count) bytes"
    }

    /// The bytes its files are taken to hold until its walk says (``AEAExtractionOptions/countedBytes``): an RPM's as its header
    /// says, else the stream's size, three times it when it's compressed.
    public var estimatedByteCount: Int {
        if let installed = rpm?.installedSize { return installed }
        return compression == nil && blocks == nil ? range.count : range.count.multipliedReportingOverflow(by: 3).partialValue
    }

    /// The compression of the stream at `range` of `file`, and where it starts: none for bytes that are a tar or cpio
    /// header as they are (an empty range among them).
    private static func compression(of file: InputFile, range: Range<Int>, extension ext: String?) throws(AEAError) -> (DecompressionFormat?, Int) {
        let head = try AEAArchive.read(file, at: range.lowerBound, count: min(range.count, 512))
        if Self.kind(of: head) != nil { return (nil, range.lowerBound) }
        // A stripped RPM payload, stored.
        if head.starts(with: "07070X".utf8) { return (nil, range.lowerBound) }
        // A package names its compression; a tar of no entries is zeros only.
        if ext == nil, head.count >= 512, head.allSatisfy({ $0 == 0 }) { return (nil, range.lowerBound) }
        let (format, start) = try CompressedFile.format(of: Array(head.prefix(16)), pathExtension: ext)
        return (format, range.lowerBound + start)
    }

    /// The archive a stream's first bytes start: cpio by its first header (the magic, fields that parse, a name size
    /// that fits, and the name's NUL where the header puts it, when `first` reaches it: a text starting `070701` isn't
    /// one), tar by its header's checksum.
    public static func kind(of first: [UInt8]) -> Kind? {
        let bytes = first.span.bytes
        if let size = Cpio.headerSize(magic: bytes), bytes.byteCount >= size {
            let header = size == Cpio.headerSize ? try? Cpio.parseHeader(bytes) : try? Cpio.parseNewcHeader(bytes)
            if let header, header.nameSize >= 1, header.nameSize <= CpioWalker.maximumHeaderAndName {
                let nameEnd = size + header.nameSize
                if nameEnd > bytes.byteCount || bytes.byte(at: nameEnd - 1) == 0 { return .cpio }
            }
        }
        if Tar.startsAnArchive(bytes) { return .tar }
        return nil
    }

    /// Closes the file: the end of reading it. Safe to call more than once.
    public func close() {
        if ownsFile { file.close() }
    }

    var streamFormat: StreamFormat {
        switch kind {
        // A split file's last parts may be missing: its tar must end as one does.
        case .tar: file.isSplit ? .splitTar : .tar
        case .cpio: rpm?.isStripped == true ? .rpm : memberSize.map { .segmentedCpio(memberSize: $0) } ?? .cpio
        case .ar: .ar
        }
    }

    /// What a walk of this archive adds as a package: an RPM's file table, and `._NAME` entries left as files.
    var package: PackageWalk? {
        rpm.map { PackageWalk(files: $0.isStripped ? $0.header : nil) }
    }

    /// The archive's bytes as blocks (not yet running): the file's slices, or its stream decoded.
    func source(_ options: AEAReadOptions, heldBeyondDecoding held: Int) -> any ChunkSource {
        if let blocks { return blocks.source(file: file, range: range, options: options, heldBeyondDecoding: held) }
        let walk = ExtractionSink.walkBuffers(held: held, blockCapacity: blockSize)
        let carry = AppleArchive.headerCarryCapacity
        guard let compression else {
            return FileBlocks(
                stage: ArchiveFileStage(file: file), slices: blockSize, file: range, extraBuffers: options.resolvedExtraBuffers(held: held, decoders: 1),
                heldBuffers: held, consumerBuffers: walk, carryCapacity: carry, budget: options.resolvedBufferBudget(held: held)
            )
        }
        // Independent units (xz blocks, bzip2 blocks, Zstandard frames) decode in parallel; one stream in order.
        let decoders = options.decoders(for: compression, into: held > 0 ? .files : .memory)
        return ParallelStreamSource.make(
            stage: ArchiveFileStage(file: file, for: compression, count: range.upperBound - streamStart, decoders: decoders), format: compression, file: streamStart..<range.upperBound, blockSize: blockSize, decoders: decoders,
            chosenFor: options.chosenResources, extraBuffers: options.resolvedExtraBuffers(held: held, decoders: decoders), heldBuffers: held,
            consumerBuffers: walk, carryCapacity: carry, budget: options.resolvedBufferBudget(held: held)
        )
    }

    /// Extracts the archive into `destination`, a directory the caller opened (the options' policies on a duplicate of
    /// its descriptor, as the other archives' `extract(into:options:)`).
    @concurrent @discardableResult
    public func extract(into destination: Destination, options: AEAExtractionOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let target = try Extractor.reopen(destination, options: options)
        // Of a selection, only when asked, as a `.xip`'s (``AEAExtractionOptions/authenticatesContent``).
        guard let checksum, options.read.verifyChecksums, options.filter == nil || options.authenticatesContent else {
            return try await extract(into: target, options)
        }
        // If the extraction throws, leaving the scope cancels the check (and waits for it).
        async let mismatch = checksum.check(file, range)
        let statistics = try await extract(into: target, options)
        if let failure = await mismatch { throw failure }
        return statistics
    }

    private nonisolated(nonsending) func extract(into target: Destination, _ options: AEAExtractionOptions) async throws(AEAError) -> AEAStatistics {
        try await Extractor.extract(
            source(options.read, heldBeyondDecoding: options.heldBuffers), format: streamFormat, into: target, options: options,
            expectedBytes: estimatedByteCount, reader: self, package: package
        )
    }

    /// Decodes the archive and calls `body` with each entry, in order.
    @concurrent @discardableResult
    public func forEachEntry(options: AEAReadOptions = .init(), _ body: @escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics {
        try await Lister.list(source(options, heldBeyondDecoding: 0), format: streamFormat, package: package, body)
    }

    /// Decodes the archive and parses every entry, making nothing: whether it's intact (the compression's checks,
    /// tar's header checksums; an RPM's header and payload digests).
    @concurrent @discardableResult
    public func verify(options: AEAReadOptions = .init()) async throws(AEAError) -> AEAStatistics {
        guard let rpm else {
            guard let checksum, options.verifyChecksums else {
                return try await Lister.list(source(options, heldBeyondDecoding: 0), format: streamFormat, package: nil, nil)
            }
            async let mismatch = checksum.check(file, range)
            let statistics = try await Lister.list(source(options, heldBeyondDecoding: 0), format: streamFormat, package: nil, nil)
            if let failure = await mismatch { throw failure }
            return statistics
        }
        try rpm.checkDigestsAreWellFormed()
        try rpm.checkHeader()
        // The payload's digest beside the walk (a second read, from the cache: hashing the decoded blocks instead
        // would serialize the walk on the hash). A failure or a throw leaves the scope, which cancels it.
        async let mismatch = rpm.checkPayload(file)
        let statistics = try await Lister.list(source(options, heldBeyondDecoding: 0), format: streamFormat, package: package, nil)
        if let failure = await mismatch { throw failure }
        return statistics
    }
}
