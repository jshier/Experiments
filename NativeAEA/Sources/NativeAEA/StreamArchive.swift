public import BytesCompression
import BytesCompressionAsync
public import Disk
public import System

/// A tar or cpio archive, plain or inside a compressed stream (`.tar`, `.tar.gz`/`.tgz`, `.tar.bz2`, `.tar.xz`,
/// `.tar.zst`, `.cpio`, `.cpgz`, …): walked by NativeAEA's tar and cpio walkers into Disk's extraction, as `.aar` files
/// and `.xip` contents are, so planning, pieces, hard links, extended attributes, progress, and cancellation are theirs.
public final class StreamArchive: Sendable {
    /// What the stream holds.
    public enum Kind: Sendable, Hashable {
        case tar, cpio
    }

    public let path: FilePath
    public let kind: Kind
    /// The compression around the archive, or `nil` for a plain one.
    public let compression: DecompressionFormat?
    /// The file's size.
    public let size: Int
    private let file: InputFile
    /// The compressed stream's start (after `.lzma`'s header), or 0.
    private let streamStart: Int

    /// The bytes per block a plain archive is read in, and a compressed one decoded into, by default.
    static let defaultBlockSize = 1 << 20
    /// The bytes per block this archive is read in (or decoded into).
    let blockSize: Int

    /// Opens `path`: a compressed stream (by its magic, or `.lzma`'s extension) or a plain file, holding a tar or cpio
    /// archive (by its first 512 decoded bytes).
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` when the file (decoded) is neither.
    public convenience init(path: FilePath) throws(AEAError) {
        try self.init(path: path, blockSize: Self.defaultBlockSize)
    }

    /// Opens `path`, read in blocks of `blockSize` bytes: for tests that put headers across blocks' ends (the walkers
    /// carry a header cut by a block's end into the next one), at any place.
    ///
    /// - Parameter blockSize: The bytes per block, at least 1 (and with the walkers' carries, at most the carry region's
    ///   65,536 bytes less than a pool buffer: any size up to the default).
    package init(path: FilePath, blockSize: Int) throws(AEAError) {
        precondition(blockSize >= 1 && blockSize <= Self.defaultBlockSize, "A block size from 1 byte to 1 MiB")
        self.blockSize = blockSize
        // Closed by `close()`, or here if `init` throws.
        let file = try AEAArchive.open(path)
        do throws(AEAError) {
            let head = try AEAArchive.read(file, at: 0, count: min(file.count, 512))
            let first: [UInt8]
            // A plain tar first: its first member's name can spell a compressed format's magic (`bvx2…`, `BZh9…`).
            if !Tar.startsAnArchive(head.span.bytes),
               let (format, start) = try? CompressedFile.format(of: Array(head.prefix(16)), pathExtension: path.extension) {
                compression = format
                streamStart = start
                let compressed = try CompressedFile(path: path)
                defer { compressed.close() }
                first = try compressed.decodedPrefix(512)
            } else {
                compression = nil
                streamStart = 0
                first = head
            }
            guard let kind = Self.kind(of: first) else { throw .invalidArchive("not a tar or cpio archive") }
            self.kind = kind
        } catch {
            file.close()
            throw error
        }
        self.file = file
        self.path = path
        size = file.count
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
                if nameEnd > bytes.byteCount || bytes.load(fromByteOffset: nameEnd - 1, as: UInt8.self) == 0 { return .cpio }
            }
        }
        if Tar.startsAnArchive(bytes) { return .tar }
        return nil
    }

    /// Closes the file: the end of reading it. Safe to call more than once.
    public func close() {
        file.close()
    }

    var streamFormat: StreamFormat {
        kind == .tar ? .tar : .cpio
    }

    /// The archive's bytes as blocks (not yet running): the file's slices, or its stream decoded.
    func source(_ options: AEAReadOptions, heldBeyondDecoding held: Int) -> any ChunkSource {
        let stage = ArchiveFileStage(file: file)
        let walk = ExtractionSink.walkBuffers(held: held, blockCapacity: blockSize)
        let carry = AppleArchive.headerCarryCapacity
        guard let compression else {
            return FileBlocks(
                stage: stage, slices: blockSize, file: 0..<size, decoders: options.decodeThreads, extraBuffers: options.resolvedExtraBuffers(held: held),
                heldBuffers: held, consumerBuffers: walk, carryCapacity: carry, budget: options.resolvedBufferBudget(held: held)
            )
        }
        // Independent units (xz blocks, bzip2 blocks, Zstandard frames) decode in parallel; one stream in order.
        return ParallelStreamSource.make(
            stage: stage, format: compression, file: streamStart..<size, blockSize: blockSize, decoders: options.decodeThreads,
            extraBuffers: options.resolvedExtraBuffers(held: held), heldBuffers: held, consumerBuffers: walk, carryCapacity: carry, budget: options.resolvedBufferBudget(held: held)
        )
    }

    /// Extracts the archive into `destination`, a directory the caller opened (the options' policies on a duplicate of
    /// its descriptor, as the other archives' `extract(into:options:)`).
    @concurrent @discardableResult
    public func extract(into destination: Destination, options: AEAExtractionOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let target = try Extractor.reopen(destination, options: options)
        return try await Extractor.extract(
            source(options.read, heldBeyondDecoding: options.heldBuffers), format: streamFormat, into: target, options: options,
            expectedBytes: compression == nil ? size : 3 * size
        )
    }

    /// Decodes the archive and calls `body` with each entry, in order.
    @concurrent @discardableResult
    public func forEachEntry(options: AEAReadOptions = .init(), _ body: @escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics {
        try await Lister.list(source(options, heldBeyondDecoding: 0), format: streamFormat, body)
    }

    /// Decodes the archive and parses every entry, making nothing: whether it's intact (the compression's checks,
    /// tar's header checksums).
    @concurrent @discardableResult
    public func verify(options: AEAReadOptions = .init()) async throws(AEAError) -> AEAStatistics {
        try await Lister.list(source(options, heldBeyondDecoding: 0), format: streamFormat, nil)
    }
}
