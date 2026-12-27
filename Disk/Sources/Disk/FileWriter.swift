import Bytes
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How a file ended up stored.
package enum StoredForm: Sendable, Hashable {
    /// An ordinary file.
    case plain
    /// APFS-compressed, the data inline in the `com.apple.decmpfs` attribute.
    case inline
    /// APFS-compressed, the data in the resource fork.
    case resourceFork
    /// Not written: something was there and the policy is ``ExistingItemPolicy/skip``.
    case skipped
}

/// What a finished file takes as stored, for the progress (``ExtractionProgress/storedBytes``): the bytes written (a
/// plain file's size; an inline attribute's bytes; a fork's, table and zlib's map included, and the 16-byte header),
/// and its codec's bit (0: plain).
struct StoredSize {
    var bytes: Int
    var codecBit = 0

    /// A plain file of `size` bytes.
    @inline(__always)
    static func plain(_ size: Int) -> StoredSize { StoredSize(bytes: size) }

    /// The `decmpfs` attribute with the data inline, `count` bytes in all.
    @inline(__always)
    static func inline(_ count: Int, _ codec: DiskCodec) -> StoredSize { StoredSize(bytes: count, codecBit: codec.progressBit) }

    /// A resource fork of `forkCount` bytes and the attribute's header.
    @inline(__always)
    static func fork(_ forkCount: Int, _ codec: DiskCodec) -> StoredSize {
        StoredSize(bytes: forkCount + Decmpfs.headerSize, codecBit: codec.progressBit)
    }
}

/// A writer's scratch and the steps of writing one file, each synchronous: compressing (CPU work) apart from the calls.
/// ``FileWriter`` runs the steps in turn; the scheduler's writers compress and hand the calls to a file system lane
/// (``FileSystemLanes``), which uses the scratch while the writer waits. Everything is allocated once: nothing per file. Each buffer is made the first
/// time it's needed (a writer of plain files whole never makes its output, table, chunk, or staging buffer), and the
/// scheduler's writers make the core itself on their first job: a writer that gets none allocates nothing.
@safe
struct WriterCore: ~Copyable {
    let destination: Destination
    /// Holds the path buffer: this core's own, or the extraction's, shared by its writers (each its own part).
    private let pathStorage: RawStorage
    /// The current file's path, NUL-terminated (``pathCapacity`` bytes, in `pathStorage`); while a prepared file is made,
    /// its copy in the prepared files' arena (`makePrepared`).
    var path: UnsafeMutableRawPointer
    private var outputStorage: RawStorage?
    private var tableStorage: RawStorage?
    private var stagingStorage: RawStorage?
    private var chunkStorage: RawStorage?
    private var forkStorage: RawStorage?
    private let stagingCapacity: Int
    private var encodersStorage: ChunkEncoders?
    private var unpacker: ForkUnpacker?
    /// Small whole files prepared to be made together (``PreparedFiles``): the scheduler's writers only.
    var prepared: PreparedFiles

    /// The chunk encoders, made on the first compressed file: a writer of plain files never makes them (one malloc per
    /// writer that got a job, before).
    var encoders: ChunkEncoders {
        mutating get {
            if let encodersStorage { return encodersStorage }
            let made = ChunkEncoders()
            encodersStorage = made
            return made
        }
    }

    /// Compressed output: a batch of chunks, then a slot for one more (pieces compress there before moving output in
    /// place); also room for the header before an inline attribute and a one-batch file's table before its chunks.
    var output: RawStorage {
        mutating get {
            if let outputStorage { return outputStorage }
            let storage = RawStorage(byteCount: Self.outputCapacity)
            outputStorage = storage
            return storage
        }
    }

    /// A streamed or batched file's chunk table (``reserveTable(chunks:layout:)`` makes room for a file's).
    var table: RawStorage {
        mutating get {
            if let tableStorage { return tableStorage }
            let storage = RawStorage(byteCount: 64 * 1024, alignment: RawStorage.small)
            tableStorage = storage
            return storage
        }
    }

    /// Small files gathered from several writes (decoded, or across buffers).
    var staging: RawStorage {
        mutating get {
            if let stagingStorage { return stagingStorage }
            let storage = RawStorage(byteCount: stagingCapacity)
            stagingStorage = storage
            return storage
        }
    }

    /// A resource fork the source writes (``FileOutput/writeResourceFork(_:)``), up to the staging capacity, gathered
    /// for one `fsetxattr` when the file is finished; a larger one's next bytes, set when the buffer fills
    /// (``forkCapacity``). Apart from `staging`, which the data may be using.
    var fork: RawStorage {
        mutating get {
            if let forkStorage { return forkStorage }
            let storage = RawStorage(byteCount: forkCapacity)
            forkStorage = storage
            return storage
        }
    }

    /// The fork buffer's size: the staging capacity, and at least exFAT's and FAT's smallest first fork write (a large
    /// fork's first `fsetxattr` is a full buffer).
    var forkCapacity: Int { max(stagingCapacity, Destination.smallestResourceFork) }

    /// A streamed file's partial chunk; a piece's chunk that starts in earlier pieces.
    var chunk: RawStorage {
        mutating get {
            if let chunkStorage { return chunkStorage }
            let storage = RawStorage(byteCount: Decmpfs.chunkSize)
            chunkStorage = storage
            return storage
        }
    }

    static let outputCapacity = (Decmpfs.batchChunks + 2) * (Decmpfs.chunkSize + 1) + (Decmpfs.batchChunks + 2) * 4 + 64
    /// A path buffer's size: two paths under `PATH_MAX` bytes and their NULs (a job's own, and the earlier item's it
    /// sets aside under ``DuplicatePolicy/keepLast``).
    static var pathCapacity: Int { 2 * (Int(PATH_MAX) + 1) }

    /// Scratch with its own path buffer.
    init(_ destination: Destination, stagingCapacity: Int) {
        let storage = RawStorage(byteCount: Self.pathCapacity, alignment: RawStorage.small)
        // Unsafe: `storage`'s base pointer as the path buffer. Safe: `pathCapacity` bytes just allocated, and the core
        // keeps `storage` (its `pathStorage`) for as long as it has the pointer.
        unsafe self.init(destination, stagingCapacity: stagingCapacity, path: storage.base, in: storage)
    }

    /// Scratch whose path buffer is ``pathCapacity`` bytes at `path`, in `storage` (which the core keeps alive).
    /// Its prepared files (``PreparedFiles``) up to `preparedFiles` files and `preparedBytes` bytes (a writer's
    /// settings; a lane's core and `FileWriter`'s prepare none).
    init(
        _ destination: Destination, stagingCapacity: Int, path: UnsafeMutableRawPointer, in storage: RawStorage,
        preparedFiles: Int = 1, preparedBytes: Int = 0
    ) {
        self.destination = destination
        pathStorage = storage
        // Unsafe: stores the caller's pointer. Safe: `pathCapacity` bytes within `storage` (the caller's contract),
        // which `pathStorage`, set above, keeps allocated as long as the core.
        unsafe self.path = path
        self.stagingCapacity = stagingCapacity
        prepared = PreparedFiles(
            largestFile: Self.largestPreparedFile(stagingCapacity: stagingCapacity), fileLimit: preparedFiles, byteLimit: preparedBytes
        )
    }

    /// The largest file prepared to be made with others: one that always ends in one whole write (gathered, at most, in
    /// the staging buffer) of one batch of chunks (never `Form.batches`).
    static func largestPreparedFile(stagingCapacity: Int) -> Int {
        min(stagingCapacity, Decmpfs.batchChunks * Decmpfs.chunkSize)
    }

    // Unsafe (the property below): the path buffer as a C string, which `PathRef` measures (`strlen`) and keeps a
    // pointer to. Safe: `setPath` (or the queue's `pop`) wrote a path and its NUL there before any file is worked on;
    // the buffer lives as long as the core, and the reference is read only while this file's path is still in it.
    /// The path buffer, NUL-terminated (set by `setPath`).
    var pathRef: PathRef { unsafe PathRef(cString: path.assumingMemoryBound(to: CChar.self)) }

    /// Copies `count` path bytes into the path buffer, NUL-terminated.
    mutating func setPath(_ bytes: UnsafeRawPointer, count: Int) {
        // Unsafe (the next two): copies the caller's bytes into the path buffer and stores a NUL after them. Safe:
        // `count` is under `PATH_MAX` (an `EntryPath`'s bytes) and the buffer holds `PATH_MAX + 1`, so `count + 1`
        // bytes fit; the caller keeps `count` bytes at `bytes` valid for the call.
        unsafe path.copyMemory(from: bytes, byteCount: count)
        unsafe path.storeBytes(of: 0, toByteOffset: count, as: UInt8.self)
    }

    /// Room for the table of a fork of `chunks` chunks in `layout` (``ForkLayout/tableCapacity(chunks:)``).
    mutating func reserveTable(chunks: Int, layout: ForkLayout) {
        let count = layout.tableCapacity(chunks: chunks)
        if count > (tableStorage?.byteCount ?? 0) {
            tableStorage = RawStorage(byteCount: max(count, 64 * 1024), alignment: RawStorage.small)
        }
    }

    // MARK: Compressing (outside the file system limit)

    enum Form {
        case plain
        /// The `decmpfs` attribute with the data inline: the first `count` bytes of `output`; its codec.
        case inline(Int, DiskCodec)
        /// The resource fork: the first `count` bytes of `output`, table and chunks; its codec (the header's type).
        case fork(Int, DiskCodec)
        /// More than one batch of chunks: compressed and written a batch at a time.
        case batches(StoragePolicy)

        /// What a file of `count` bytes stored in this form takes (not `batches`, whose fork's end is known only once
        /// written).
        @inline(__always)
        func stored(count: Int) -> StoredSize {
            switch self {
            case let .inline(attributeCount, codec): .inline(attributeCount, codec)
            case let .fork(forkCount, codec): .fork(forkCount, codec)
            case .plain, .batches: .plain(count)
            }
        }
    }

    /// Decides how a whole file in memory is stored, compressing it if it fits one batch.
    mutating func prepare(_ data: UnsafeRawPointer?, count: Int, storage: Storage) -> Form {
        // `data` is `count` bytes the caller keeps valid for the call. The output (`outputCapacity` bytes) holds a table
        // (at most zlib's for 16 chunks: 392 bytes), 16 chunks of a chunk and one byte each (the most `compress`
        // writes), and zlib's 50-byte map, with room to spare.
        // Unsafe: reads the optional pointer. Safe: only its value, tested for `nil`.
        guard case let .compressed(policy) = storage, destination.compresses, let data = unsafe data, count > 0 else { return .plain }
        let layout = policy.codec.forkLayout
        guard Decmpfs.forkFits(size: count, layout: layout) else { return .plain }
        // Unsafe: a span over the file's first bytes, with no lifetime the compiler can check. Safe: at most `count`
        // of the caller's bytes; `skips` only reads it, during the call.
        if unsafe policy.skips(size: count, first: RawSpan(_unsafeStart: data, byteCount: min(count, 8))) { return .plain }
        let chunkCount = (count + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
        let tableCount = layout.dataStart(chunks: chunkCount)
        // Unsafe: the output storage's base pointer. Safe: `outputCapacity` bytes that the core owns (`outputStorage`)
        // for longer than this call, the only user of `out`.
        let out = unsafe output.base
        let codec = policy.codec
        if chunkCount == 1 {
            // Header room first, so an inline attribute is one contiguous write.
            // Unsafe: the file and the output after 16 bytes to `compress`. Safe: one chunk's `count` bytes of `data`;
            // a chunk and one byte of room at offset 16, well within the output.
            let compressed = unsafe encoders.compress(data, count: count, into: out + Decmpfs.headerSize, policy: policy)
            if policy.allowsInline, Decmpfs.headerSize + compressed <= Decmpfs.maximumInlineAttribute {
                let header = Decmpfs.header(type: codec.types.inline, size: count)
                // Unsafe: copies the header from the span's buffer to the output's start. Safe: the header is 16
                // bytes (`headerSize`), valid inside `withUnsafeBytes`, so non-`nil`; the output's first 16 are free.
                header.span.withUnsafeBytes { unsafe out.copyMemory(from: $0.baseAddress!, byteCount: Decmpfs.headerSize) }
                return .inline(Decmpfs.headerSize + compressed, codec)
            }
            guard policy.allowsFork else { return .plain }
            // Too big for inline: the same chunk after a one-chunk table (8 bytes; zlib's 272).
            let end = tableCount + compressed
            guard policy.pays(layout.forkCount(end: end), count) else { return .plain }
            // Unsafe: moves the chunk from offset 16 to `tableCount`, overlapping. Safe: both ranges are within the
            // output (`compressed` is at most a chunk and one byte, `tableCount` at most 272), and `copyMemory` allows
            // overlap.
            unsafe (out + tableCount).copyMemory(from: out + Decmpfs.headerSize, byteCount: compressed) // memmove.
            // Unsafe (the next three): the table's entry, completed, before the chunk; the trailer after it. Safe: the
            // table's `tableCount` bytes at the output's start; the trailer's (at most 50) at `end`, within the output.
            unsafe layout.storeEntry(out, index: 0, offset: tableCount)
            _ = unsafe layout.completeTable(out, chunks: 1, end: end)
            unsafe layout.storeTrailer(out + end)
            return .fork(layout.forkCount(end: end), codec)
        }
        guard policy.allowsFork else { return .plain }
        guard count <= Decmpfs.batchChunks * Decmpfs.chunkSize else { return .batches(policy) }
        // One batch: the table, chunks, and trailer contiguous, written once, unless compressing doesn't pay.
        var offset = tableCount
        for chunk in 0..<chunkCount {
            // Unsafe: stores chunk `chunk`'s table entry. Safe: `chunk < chunkCount <= 16`, so within the table's
            // `tableCount` bytes at the output's start, before the first chunk's bytes.
            unsafe layout.storeEntry(out, index: chunk, offset: offset)
            let start = chunk * Decmpfs.chunkSize
            // Unsafe: one chunk of the file and the output at `offset` to `compress`. Safe: `start < count`, and the
            // chunk's length is what's left of `count`, at most 64 KiB; `offset` is at most the table (392 bytes) and
            // 15 chunks of a chunk and one byte, leaving the chunk and one byte `compress` needs within the output.
            offset += unsafe encoders.compress(data + start, count: min(Decmpfs.chunkSize, count - start), into: out + offset, policy: policy)
        }
        guard policy.pays(layout.forkCount(end: offset), count) else { return .plain }
        // Unsafe (both): completes the table at the output's start and stores the trailer after the chunks. Safe: the
        // table's `tableCount` bytes, every entry stored above; the trailer's (at most 50) at `offset`, at most 392 bytes
        // and 16 chunks of a chunk and one byte into the output, which has two chunks more.
        _ = unsafe layout.completeTable(out, chunks: chunkCount, end: offset)
        unsafe layout.storeTrailer(out + offset)
        return .fork(layout.forkCount(end: offset), codec)
    }

    /// Compresses chunks `first..<end` of `data` (a whole file of `count` bytes) into `output`, recording their offsets
    /// from `forkOffset` in the table.
    ///
    /// - Returns: The bytes written to `output`.
    mutating func compressBatch(_ data: UnsafeRawPointer, count: Int, chunks: Range<Int>, forkOffset: Int, policy: StoragePolicy) -> Int {
        // The caller's contract: `data` is the whole file (`count` bytes, valid for the call), `chunks` are chunks of
        // it, at most a batch (16), and `reserveTable` has made room for the file's table in the codec's layout.
        var written = 0
        let layout = policy.codec.forkLayout
        for index in chunks {
            // Unsafe: stores chunk `index`'s entry in the table. Safe: `index` is a chunk of the file, so within the
            // table reserved; the table storage is the core's.
            unsafe layout.storeEntry(table.base, index: index, offset: forkOffset + written)
            let start = index * Decmpfs.chunkSize
            // Unsafe: one chunk of the file and the output at `written` to `compress`. Safe: `start < count` (a chunk
            // of the file), its length what's left of `count`, at most 64 KiB; `written` is at most 15 chunks of a
            // chunk and one byte, leaving the chunk and one byte `compress` needs within `outputCapacity`.
            written += unsafe encoders.compress(data + start, count: min(Decmpfs.chunkSize, count - start), into: output.base + written, policy: policy)
        }
        return written
    }

    // MARK: File system calls (inside the limit)

    /// Creates the file at the path buffer (`leaf` bytes in, relative to `directory`), owner-writable.
    ///
    /// - Returns: The descriptor, or -1 if skipped.
    func create(directory: Int32, leaf: Int, mode final: mode_t) throws(DiskError) -> Int32 {
        // Unsafe: a C string from `leaf` bytes into the path buffer. Safe: the buffer holds the file's NUL-terminated
        // path (`setPath`, or the queue's `pop`), and `leaf` is where its last component starts (the caller's
        // contract), so at or before the NUL; bytes are `CChar`-compatible.
        let name = unsafe path.advanced(by: leaf).assumingMemoryBound(to: CChar.self)
        // Unsafe: `name` to `createFile`. Safe: NUL-terminated, in the core's buffer, which isn't changed during the
        // call; `createFile` doesn't keep it.
        return try unsafe destination.createFile(directory, name, mode: destination.creationMode(final), path: pathRef)
    }

    /// Creates the file, making its parents if it had none (``FileWriter``'s path; the scheduler made them).
    func createMakingParents(count: Int, mode final: mode_t) throws(DiskError) -> Int32 {
        do throws(DiskError) {
            return try create(directory: destination.root, leaf: 0, mode: final)
        } catch let .system(_, _, errno) where errno == .noSuchFileOrDirectory {
            // Unsafe: the path buffer as a C string to `makeParents`. Safe: it holds the path's `count` bytes and a
            // NUL (`setPath`, the caller's contract), in the core's buffer, unchanged during the call.
            try unsafe destination.makeParents(of: path.assumingMemoryBound(to: CChar.self), count: count)
            return try create(directory: destination.root, leaf: 0, mode: final)
        }
    }

    /// Writes `form` (and `data` for a plain file, timed for `slots`' container) to the new file.
    ///
    /// - Returns: Whether it's compressed.
    mutating func write(_ descriptor: Int32, form: Form, data: UnsafeRawPointer?, count: Int, slots: VolumeSlots?) throws(DiskError) -> Bool {
        switch form {
        case .plain:
            // Unsafe: reads the optional pointer, then passes it to `writeMeasured`. Safe: `data`, when not `nil`, is
            // `count` bytes the caller keeps valid for the call; `writeMeasured` only reads them, during it.
            if let data = unsafe data, count > 0 {
                try unsafe FileIO.writeMeasured(descriptor, data, count: count, at: 0, path: pathRef, slots: slots)
            }
            return false
        case let .inline(attributeCount, _):
            // Unsafe: the output's base to `setAttribute`. Safe: `prepare` (which made this form) wrote the header
            // and chunk into the output's first `attributeCount` bytes; the storage is the core's, read during the call.
            try unsafe setAttribute(descriptor, Decmpfs.attribute, output.base, count: attributeCount, position: 0)
            return true
        case let .fork(forkCount, codec):
            // Unsafe: the output's base to `setAttribute`. Safe: `prepare` wrote the table and chunks into the
            // output's first `forkCount` bytes; the storage is the core's, read during the call.
            try unsafe setAttribute(descriptor, Decmpfs.resourceFork, output.base, count: forkCount, position: 0)
            try setHeader(descriptor, type: codec.types.fork, size: count)
            return true
        case .batches:
            preconditionFailure("batches are written by the caller")
        }
    }

    /// The quarantine, the extended attributes (`attributes`), and the one call that sets times, owner, mode, and flags;
    /// or, for a file finished after the writers (`deferred`, which has no `attributes` here), only `UF_COMPRESSED`.
    ///
    /// - Returns: For a file with `attributes`, what kept one of them, or its mode, times, and flags, from being set: the
    ///   file stays, with the rest (as the pass after the writers leaves one), and its entry's failure is the caller's to
    ///   record. What would leave it unreadable or without its quarantine is thrown.
    func finish(
        _ descriptor: Int32, metadata: EntryMetadata, mode final: mode_t, compressed: Bool, deferred: Bool, attributes blob: AttributeBlob
    ) throws(DiskError) -> DiskError? {
        if deferred {
            try destination.quarantine(descriptor, path: pathRef)
            if compressed {
                var flags = AttributeList(times: EntryTimes(), owner: nil, mode: nil, flags: UInt32(UF_COMPRESSED))
                if flags.apply(descriptor) != 0 { throw .system("setattrlist", path: pathRef, code: errno) }
            }
            return nil
        }
        let created = destination.createdMode(destination.creationMode(final))
        var attributes = destination.attributes(metadata, mode: final, created: created, compressed: compressed)
        if !blob.isEmpty { return try finish(descriptor, setting: blob, &attributes, compressed: compressed) }
        try destination.finish(descriptor, attributes: &attributes, path: pathRef)
        return nil
    }

    /// ``finish(_:metadata:mode:compressed:deferred:attributes:)`` for a file with extended attributes: out of line, most
    /// have none.
    @inline(never)
    private func finish(
        _ descriptor: Int32, setting blob: AttributeBlob, _ attributes: inout AttributeList, compressed: Bool
    ) throws(DiskError) -> DiskError? {
        try destination.quarantine(descriptor, path: pathRef)
        var failure: DiskError?
        do throws(DiskError) {
            // (No resource fork among them: the planner leaves those to the pass after the writers.)
            try EntryAttributes.applyExtendedAttributes(
                descriptor, blob.bytes, path: pathRef, skippingQuarantine: destination.options.quarantine != nil, destination: destination
            )
        } catch {
            failure = error
        }
        do throws(DiskError) {
            try destination.apply(&attributes, descriptor, path: pathRef)
        } catch {
            if compressed {
                // Without the flag a compressed file reads as empty: that alone, or the file goes.
                var flags = AttributeList(times: EntryTimes(), owner: nil, mode: nil, flags: UInt32(UF_COMPRESSED))
                if flags.apply(descriptor) != 0 { throw error }
            }
            if failure == nil { failure = error }
        }
        return failure
    }

    /// Sets `count` bytes of the resource fork a source wrote (``FileOutput/writeResourceFork(_:)``) at `position`, of a
    /// fork of `size` bytes. A volume that can't hold it (``Destination/refusesResourceFork(_:size:)``) counts the file
    /// in ``VolumeShortfalls/filesWithoutResourceForks`` (what was set of it removed) and returns `false`; any other
    /// error throws.
    func setResourceFork(_ descriptor: Int32, _ bytes: UnsafeRawPointer, count: Int, position: Int, size: Int) throws(DiskError) -> Bool {
        // Unsafe: the caller's bytes to `fsetxattr`. Safe: the caller's `count` readable bytes, valid for this call.
        if unsafe Sys.fsetxattr(descriptor, Decmpfs.resourceFork, bytes, count, position) == 0 { return true }
        let code = errno
        guard Destination.refusesResourceFork(code, size: size) else { throw .system("setxattr fork", path: pathRef, code: code) }
        // An appended fork refused past its start: what was set of it is removed, so the file is kept without any.
        // Unsafe: a C string to `fremovexattr`. Safe: a string constant's, valid for the call.
        if position > 0, unsafe Sys.fremovexattr(descriptor, Decmpfs.resourceFork) != 0 {
            throw .system("removexattr fork", path: pathRef, code: errno)
        }
        destination.resourceForkRefused()
        return false
    }

    func setAttribute(_ descriptor: Int32, _ name: String, _ bytes: UnsafeRawPointer, count: Int, position: Int) throws(DiskError) {
        // Unsafe: passes the caller's bytes on. Safe: the caller's contract, as `setAttribute(…path:)` needs.
        try unsafe Self.setAttribute(descriptor, name, bytes, count: count, position: position, path: pathRef)
    }

    /// Sets `count` bytes of attribute `name` at `position` (a file whose path is `path`, for messages).
    static func setAttribute(_ descriptor: Int32, _ name: String, _ bytes: UnsafeRawPointer, count: Int, position: Int, path: PathRef) throws(DiskError) {
        // Unsafe: `name`'s C string and `bytes` to `fsetxattr`. Safe: the string's temporary lasts for the call;
        // `bytes` is the caller's `count` readable bytes, valid for this call (the contract), read only during it.
        if unsafe Sys.fsetxattr(descriptor, name, bytes, count, position) != 0 {
            throw .system(name == Decmpfs.resourceFork ? "setxattr fork" : "setxattr decmpfs", path: path, code: errno)
        }
    }

    func setHeader(_ descriptor: Int32, type: UInt32, size: Int) throws(DiskError) {
        let header = Decmpfs.header(type: type, size: size)
        try header.span.withUnsafeBytes { bytes throws(DiskError) in
            // Unsafe: the buffer's base pointer to `setAttribute`. Safe: the header's 16 bytes (`headerSize`), so not
            // `nil`, valid inside `withUnsafeBytes`; `setAttribute` reads them before it returns.
            try unsafe setAttribute(descriptor, Decmpfs.attribute, bytes.baseAddress!, count: Decmpfs.headerSize, position: 0)
        }
    }

    /// Writes a batched file's table and header after its chunks, or, if the fork doesn't pay, rewrites it plain from
    /// `data`, the whole file still in memory.
    ///
    /// - Returns: Whether it stayed compressed.
    mutating func finishFork(_ descriptor: Int32, end: Int, size: Int, policy: StoragePolicy, data: UnsafeRawPointer) throws(DiskError) -> Bool {
        // The caller's contract: `data` is the whole file (`size` bytes, valid for the call); `reserveTable` has made
        // room for the file's table, every chunk's entry stored.
        let layout = policy.codec.forkLayout
        if !policy.pays(layout.forkCount(end: end), size) {
            // Unsafe: a C string to `fremovexattr`. Safe: a string constant's, valid for the call.
            if unsafe Sys.fremovexattr(descriptor, Decmpfs.resourceFork) != 0 { throw .system("removexattr", path: pathRef, code: errno) }
            // Unsafe: `data` to `writeFully`. Safe: the whole file's `size` bytes, the caller's, read during the call.
            try unsafe FileIO.writeFully(descriptor, data, count: size, at: 0, path: pathRef)
            return false
        }
        try writeTable(descriptor, end: end, size: size, layout: layout, entries: true)
        try setHeader(descriptor, type: policy.codec.types.fork, size: size)
        return true
    }

    /// Writes a streamed file's table (unless `writesTable` is off: pieces wrote their entries) and header after its
    /// chunks. If the fork doesn't pay, only the table: the caller rewrites the file plain from the fork
    /// (``ForkUnpacker``, whose decompression runs outside the file system lanes), then removes it.
    ///
    /// - Returns: Whether it stays compressed (`false`: unpack it).
    mutating func finishStreamedFork(_ descriptor: Int32, end: Int, size: Int, policy: StoragePolicy, writesTable: Bool = true) throws(DiskError) -> Bool {
        // The caller's contract: with `writesTable`, `reserveTable` has made room for the file's table, every chunk's
        // entry stored. The table is written either way: the unpacker reads every chunk back by it (a rare path: Xcode
        // has one such file).
        let layout = policy.codec.forkLayout
        try writeTable(descriptor, end: end, size: size, layout: layout, entries: writesTable)
        guard policy.pays(layout.forkCount(end: end), size) else { return false }
        try setHeader(descriptor, type: policy.codec.types.fork, size: size)
        return true
    }

    /// Completes the table (the chunks ending at `end`) and writes it at the fork's start, then the trailer after the
    /// chunks. Without `entries` (pieces wrote the entries themselves) only what the entries don't hold: nothing for
    /// the Apple codecs (the last piece wrote the end entry), the Resource Manager's header, length, and count.
    private mutating func writeTable(_ descriptor: Int32, end: Int, size: Int, layout: ForkLayout, entries: Bool) throws(DiskError) {
        let chunkCount = (size + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
        // Unsafe: the table storage's base. Safe: the core's, at least 64 KiB, and with `entries` the file's table
        // reserved (the callers' contract); used only during this call.
        let base = unsafe table.base
        let count: Int
        if entries {
            // Unsafe: completes the table. Safe: every entry stored, in the room reserved for the file's table.
            count = unsafe layout.completeTable(base, chunks: chunkCount, end: end)
        } else if layout == .resourceManager {
            // Unsafe: stores the header part. Safe: its 264 bytes, within the storage's 64 KiB.
            unsafe layout.storeHeader(base, chunks: chunkCount, end: end)
            count = ForkLayout.blockTable + 4
        } else {
            count = 0
        }
        // Unsafe: the table's base to `setAttribute`. Safe: the `count` bytes stored above, in the core's storage; read
        // during the call.
        if count > 0 { try unsafe setAttribute(descriptor, Decmpfs.resourceFork, base, count: count, position: 0) }
        guard layout.trailerCount > 0 else { return }
        // The table is written: its storage holds the trailer now.
        // Unsafe (both): stores the trailer at the storage's start and writes it after the chunks. Safe: its 50 bytes,
        // within the storage; read during the call.
        unsafe layout.storeTrailer(base)
        try unsafe setAttribute(descriptor, Decmpfs.resourceFork, base, count: layout.trailerCount, position: end)
    }

    /// The unpacker that rewrites a fork that didn't pay (``ForkUnpacker``), made on first use.
    var forkUnpacker: ForkUnpacker {
        mutating get {
            if let unpacker { return unpacker }
            let made = ForkUnpacker()
            unpacker = made
            return made
        }
    }

    /// Closes and removes a file that failed partway (its name: the path buffer from `leaf` in `directory`).
    func abandon(_ descriptor: Int32, directory: Int32, leaf: Int) {
        Sys.close(descriptor)
        // Unsafe: a C string from `leaf` bytes into the path buffer, to `unlinkat`. Safe: the buffer still holds the
        // failed file's NUL-terminated path, and `leaf` is where its last component starts (as for `create`).
        _ = unsafe Sys.unlinkat(directory, path.advanced(by: leaf).assumingMemoryBound(to: CChar.self), AT_SYMLINK_NOFOLLOW_ANY)
    }
}

/// Writes whole files synchronously on the calling thread: compression, then the calls. For an app or a tool writing
/// a few files; extractions use the scheduler (``Extraction``), whose writers run these same steps in parallel with
/// the calls limited.
///
/// ```swift
/// let destination = try Destination(FilePath("/tmp/out"))
/// var writer = FileWriter(destination)
/// try writer.writeFile(EntryPath(validating: "a/b.txt".utf8Span), contents: bytes.span.bytes,
///                      metadata: EntryMetadata(mode: 0o644), storage: .compressed(.appleArchive))
/// ```
///
/// Not `Sendable`: one per thread (it owns its scratch and encoders: about 1.2 MB, plus the staging capacity).
package struct FileWriter: ~Copyable {
    var core: WriterCore

    package init(_ destination: Destination) {
        core = WriterCore(destination, stagingCapacity: 1)
    }

    /// Writes a file (making missing parents), compressed as `storage` says.
    ///
    /// - Returns: How it was stored.
    @discardableResult
    package mutating func writeFile(_ path: EntryPath, contents: RawSpan, metadata: EntryMetadata = .init(), storage: Storage = .plain) throws(DiskError) -> StoredForm {
        guard !path.isRoot else { throw .unsafePath("") }
        let count = contents.byteCount
        // Unsafe: the path's bytes, as a pointer, to `setPath`. Safe: not empty (checked above), so not `nil`; an
        // `EntryPath`'s bytes, under `PATH_MAX`, as `setPath` needs; valid inside `withUnsafeBytes`, and copied there.
        path.bytes.withUnsafeBytes { unsafe core.setPath($0.baseAddress!, count: $0.count) }
        // `data` below is the contents' `count` bytes (or `nil` for none), valid inside this closure, which every use
        // of it returns within.
        return try contents.withUnsafeBytes { bytes throws(DiskError) -> StoredForm in
            let data = bytes.baseAddress
            // Unsafe: `data` to `prepare`. Safe: the span's `count` bytes, as above; `prepare` only reads them.
            let form = unsafe core.prepare(data, count: count, storage: storage)
            let final = core.destination.finalMode(metadata.mode, default: 0o644)
            let descriptor = try core.createMakingParents(count: path.bytes.byteCount, mode: final)
            if descriptor < 0 { return .skipped }
            do throws(DiskError) {
                var compressed: Bool
                var stored: StoredForm
                // Unsafe: reads the optional pointer. Safe: only its value, tested for `nil`.
                if case let .batches(policy) = form, let data = unsafe data {
                    let chunkCount = (count + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
                    core.reserveTable(chunks: chunkCount, layout: policy.codec.forkLayout)
                    var forkOffset = policy.codec.forkLayout.dataStart(chunks: chunkCount)
                    var chunk = 0
                    while chunk < chunkCount {
                        let end = min(chunkCount, chunk + Decmpfs.batchChunks)
                        // Unsafe: `data` to `compressBatch`. Safe: the whole file's `count` bytes; `chunk..<end` are at
                        // most 16 of its `chunkCount` chunks, and the table was reserved for all of them just above.
                        let written = unsafe core.compressBatch(data, count: count, chunks: chunk..<end, forkOffset: forkOffset, policy: policy)
                        // Unsafe: the output's base to `setAttribute`. Safe: the `written` bytes `compressBatch` just
                        // put there, in the core's storage; read during the call.
                        try unsafe core.setAttribute(descriptor, Decmpfs.resourceFork, core.output.base, count: written, position: forkOffset)
                        forkOffset += written
                        chunk = end
                    }
                    // Unsafe: `data` to `finishFork`. Safe: the whole file's `count` bytes, valid in this closure; the
                    // table was reserved above, every chunk's entry stored by the batches.
                    compressed = try unsafe core.finishFork(descriptor, end: forkOffset, size: count, policy: policy, data: data)
                    stored = compressed ? .resourceFork : .plain
                } else {
                    // Unsafe: `data` to `write`. Safe: the contents' `count` bytes (or `nil`), valid in this closure;
                    // `form` is what `prepare` just made from them, its bytes still in the output.
                    compressed = try unsafe core.write(descriptor, form: form, data: data, count: count, slots: nil)
                    switch form {
                    case .inline: stored = .inline
                    case .fork: stored = .resourceFork
                    default: stored = .plain
                    }
                }
                _ = try core.finish(descriptor, metadata: metadata, mode: final, compressed: compressed, deferred: false, attributes: .none)
                Sys.close(descriptor)
                return stored
            } catch {
                core.abandon(descriptor, directory: core.destination.root, leaf: 0)
                throw error
            }
        }
    }
}
