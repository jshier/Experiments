import Bytes
import BytesAsync
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A scheduled file's destination, given to its source (``ContentSource/write(_:to:)``): write the file's bytes in
/// order, in one call or several.
///
/// - One write of the whole file (the usual case): written as it is, no copy. Compression runs first, on the writer;
///   then the file system calls, on a file system lane.
/// - Several writes of a file up to `ExtractionSettings.stagingCapacity` (1 MiB): gathered in the writer's staging buffer, then
///   written as one.
/// - A bigger file (or one of unknown size): streamed, each write written as it comes (or compressed a 64 KiB chunk at
///   a time into the resource fork, a batch of 16 chunks per call).
///
/// A small whole file is prepared instead (compressed, and copied with its path into the writer's prepared files):
/// the writer makes it later, with others, in one lane's job (``PreparedFiles``).
///
/// A file planned with a resource fork takes its bytes through ``writeResourceFork(_:)``, in any order with the data's.
///
/// The file is finished (its attributes set, and closed) after ``ContentSource/write(_:to:)`` returns, so a source can
/// still fail it after its last write (a checksum that comes out wrong): throw, and the file is removed (a prepared
/// file is never made).
///
/// It uses the writer's scratch while the source writes (the writer's, lent: no allocation).
public struct FileOutput: ~Copyable {
    /// The writer's scratch: its lanes' jobs use it while the writer waits for them.
    let scratch: WriterScratch
    /// The scratch's core.
    var core: WriterCore {
        _read { yield scratch.core }
        _modify { yield &scratch.core }
    }

    let lanes: FileSystemLanes
    let timings: WorkTimings?
    let progress: ExtractionProgress.Slot?
    let directory: Int32
    let leaf: Int
    let pathCount: Int
    let metadata: EntryMetadata
    let storage: Storage
    let deferred: Bool
    /// Its extended attributes, set when it's finished.
    let attributes: AttributeBlob
    /// What kept one of `attributes` from being set: the file is made without it, its entry's failure recorded by the
    /// writer.
    private(set) var attributesFailure: DiskError?
    let finalMode: mode_t
    let stagingCapacity: Int
    /// Where the file's device and inode are recorded when it's made (a file the passes reopen), or `nil`.
    let identities: FileIdentities?
    let identity: Int

    /// The writer writing this file: 0 to ``ExtractionSettings/writers`` − 1. A source with state per writer (a decoder's
    /// tables) keeps one per index: no writer uses two at once, and each index is used by one writer at a time.
    public let writerIndex: Int

    /// The size the planner gave (`nil`: unknown).
    let expectedSize: Int?
    /// Whether Disk skips the file: something is there, and it's kept (``ExistingItemPolicy/skip``). What's written is
    /// taken and dropped, and a source with more to decode may return without writing it: the file is done.
    ///
    /// Known once Disk has tried to make the file, with no call to look first: from the first write of a file it streams
    /// (over ``ExtractionSettings/stagingCapacity``, or of unknown size); `false` until a smaller one is all written.
    public var isSkipped: Bool { result == .skipped }

    /// Bytes written so far.
    private(set) var bytesWritten = 0
    /// The resource fork's size the planner gave (0: none), at most `UInt32.max`.
    let forkSize: Int
    /// Resource fork bytes written (or gathered) so far.
    private(set) var forkWritten = 0
    /// A fork too big to gather: its bytes set so far (the fork buffer holds those after them).
    private var forkSet = 0
    /// A fork too big to gather that the volume refused (counted in ``VolumeShortfalls/filesWithoutResourceForks``):
    /// its later bytes are taken, not written.
    private var forkRefused = false
    /// Whether the file has been created (or skipped: `result` says): by the data's first write that makes it, or by a
    /// resource fork too big to gather, which makes the data stream after it.
    var created = false
    /// Whether the fork is gathered in the writer's fork buffer and written when the file is finished.
    var gathersFork: Bool { forkSize <= stagingCapacity }

    enum Mode { case initial, staged, streaming, done }
    var mode = Mode.initial
    /// How the file ended up, once done.
    var result = StoredForm.plain
    /// What it takes as stored, once done (``ExtractionProgress/storedBytes``): set with `result`.
    var stored = StoredSize.plain(0)
    /// The file, while it's open: taken and closed (or abandoned) exactly once, where its writing ends.
    var file: OwnedDescriptor?
    /// The file's descriptor, or -1 when none is open.
    var descriptor: Int32 {
        switch file {
        case let .some(open): open.raw
        case .none: -1
        }
    }

    // Streaming compressed:
    var policy: StoragePolicy?
    var forkOffset = 0
    var chunkIndex = 0
    var batchStart = 0
    var batchBytes = 0
    var partial = 0
    /// Bytes written whole, counted with the entry by `complete()` (one progress add per file).
    var uncountedBytes = 0
    /// A file written whole: its contents are written and it's still open (`descriptor`) until `complete()` finishes it
    /// (or `abandon()` removes it). Whether it's compressed.
    var unfinished: Bool?
    /// Whether a whole file is prepared (``PreparedFiles``) instead of made: the writer makes it later, with others.
    let prepares: Bool
    /// The file is prepared, the last of the core's prepared files: made later, counted then.
    private(set) var isPrepared = false
    /// Where the writer offered the files it holds prepared while the source writes (``PreparedOffers``), until they're
    /// taken back: before this file joins them.
    var offered: PreparedOffers?
    /// A wait took the files offered (to make them): this file starts a new batch.
    private(set) var preparedTaken = false

    init(
        scratch: WriterScratch, lanes: FileSystemLanes, timings: WorkTimings?, progress: ExtractionProgress.Slot?,
        directory: Int32, leaf: Int, pathCount: Int, size: Int?, metadata: EntryMetadata, storage: Storage, deferred: Bool,
        attributes: AttributeBlob = .none, stagingCapacity: Int, writerIndex: Int = 0, identities: FileIdentities? = nil, identity: Int = -1, prepares: Bool = false,
        resourceForkSize: Int = 0
    ) {
        // A forked file is plain and made by itself: never prepared (`Writer.preparesFile`).
        precondition(resourceForkSize == 0 || !prepares, "a file with a resource fork is never prepared")
        forkSize = resourceForkSize
        self.prepares = prepares
        self.identities = identity >= 0 ? identities : nil
        self.identity = identity
        self.scratch = scratch
        self.lanes = lanes
        self.timings = timings
        self.progress = progress
        self.directory = directory
        self.leaf = leaf
        self.pathCount = pathCount
        expectedSize = size
        self.metadata = metadata
        self.storage = storage
        self.deferred = deferred
        self.attributes = attributes
        self.stagingCapacity = stagingCapacity
        self.writerIndex = writerIndex
        finalMode = scratch.core.destination.finalMode(metadata.mode, default: 0o644)
    }

    // MARK: Lanes

    /// Runs `body` with `values` on a file system lane and waits for it (timed as the writer's wait for the file system).
    /// `body` captures nothing (``FileSystemLanes/run(_:_:)``).
    private func onLane<Values: Sendable, R: Sendable>(
        _ values: Values, _ body: @escaping @Sendable (Values, inout WriterCore) throws(DiskError) -> R
    ) async throws(DiskError) -> R {
        let started = timings != nil ? MonotonicClock.now : 0
        defer { timings?.add(.wait, since: started) }
        return try await lanes.run(values, body)
    }

    /// Creates the file on a lane, recording its identity (a file the passes reopen by path: ``FileIdentities``).
    ///
    /// - Returns: The descriptor, or -1 if skipped.
    private func create() async throws(DiskError) -> Int32 {
        try await onLane((scratch, directory, leaf, finalMode, identities, identity)) { values, _ throws(DiskError) -> Int32 in
            let (scratch, directory, leaf, finalMode, identities, identity) = values
            let descriptor = try scratch.core.create(directory: directory, leaf: leaf, mode: finalMode)
            if descriptor >= 0 { Self.recordIdentity(descriptor, identities, identity) }
            return descriptor
        }
    }

    /// Records the file just created, if the passes reopen it.
    @inline(__always)
    private static func recordIdentity(_ descriptor: Int32, _ identities: FileIdentities?, _ identity: Int) {
        guard let identities else { return }
        var info = stat()
        if Sys.fstat(descriptor, &info) == 0 { identities.record(identity, info) }
    }

    /// Finishes the open file on a lane (a gathered resource fork, its attributes, then `close`); a failure removes it.
    private mutating func finishAndClose(compressed: Bool) async throws(DiskError) {
        guard let open = file.take() else { return }
        let descriptor = open.release()
        // The gathered fork (`complete()` checked it's all there): after the data, before the quarantine and the one
        // `fsetattrlist` (`fsetxattr` checks the file's mode, and locking flags come last). None for 0 bytes.
        let fork = gathersFork ? forkWritten : 0
        let values = (scratch, metadata, finalMode, deferred, attributes, directory, leaf, descriptor, compressed, fork)
        attributesFailure = try await onLane(values) { values, _ throws(DiskError) -> DiskError? in
            let (scratch, metadata, finalMode, deferred, attributes, directory, leaf, descriptor, compressed, fork) = values
            let failure: DiskError?
            do throws(DiskError) {
                if fork > 0 {
                    // Unsafe: the fork buffer's base to `setResourceFork`. Safe: the `fork` bytes `writeResourceFork`
                    // gathered there (at most the buffer's `stagingCapacity`), in the core's storage, which only this
                    // job uses while the writer waits; read during the call. A volume that can't hold it is counted,
                    // and the file kept without it.
                    _ = try unsafe scratch.core.setResourceFork(descriptor, scratch.core.fork.base, count: fork, position: 0, size: fork)
                }
                failure = try scratch.core.finish(
                    descriptor, metadata: metadata, mode: finalMode, compressed: compressed, deferred: deferred, attributes: attributes
                )
            } catch {
                scratch.core.abandon(descriptor, directory: directory, leaf: leaf)
                throw error
            }
            Sys.close(descriptor)
            return failure
        }
        if fork > 0 { core.fork.giveBack(fork) }
    }

    // MARK: Writing

    /// Writes the next bytes of the file.
    ///
    /// - Throws: ``DiskError/invalidMetadata(_:)`` past the expected size; what writing throws.
    public mutating func write(_ bytes: RawSpan) async throws(DiskError) {
        let count = bytes.byteCount
        if let expectedSize, bytesWritten + count > expectedSize {
            throw .invalidMetadata("more contents than the file's size (\(expectedSize) bytes), \(core.pathRef.string)")
        }
        switch mode {
        case .initial:
            if created {
                // A resource fork too big to gather made the file first: the data streams into it.
                mode = .streaming
            } else if let expectedSize, count == expectedSize {
                // The whole file at once, in place.
                // Unsafe (both lines): the span's memory as a pointer to `writeWhole`, across the write's waits. Safe:
                // the span is borrowed for this call, so its `count` bytes stay put until `writeWhole` returns.
                try await unsafe bytes.withLentBytesAsync { lent throws(DiskError) in
                    try await unsafe writeWhole(lent.buffer.baseAddress, count: count)
                }
                bytesWritten = count
                mode = .done
                return
            } else if let expectedSize, expectedSize <= stagingCapacity {
                mode = .staged
                core.staging.reuse(expectedSize)
            } else {
                try await openStream(first: bytes)
                mode = .streaming
            }
        case .done:
            throw .invalidMetadata("contents written after the file was complete, \(core.pathRef.string)")
        case .staged, .streaming:
            break
        }
        if mode == .staged {
            // Unsafe: copies the span's bytes into the staging buffer at `bytesWritten`. Safe: `bytesWritten + count <=
            // expectedSize <= stagingCapacity` (checked on entry, and to enter this mode), the buffer's size; the
            // span's buffer is valid inside `withUnsafeBytes`, and separate from the core's staging storage.
            // (An empty write has no address and copies nothing.)
            bytes.withUnsafeBytes { buffer in
                guard let source = buffer.baseAddress else { return }
                unsafe (core.staging.base + bytesWritten).copyMemory(from: source, byteCount: buffer.count)
            }
            bytesWritten += count
            if bytesWritten == expectedSize, created {
                // A resource fork too big to gather made the file between the data's writes: the gathered data streams
                // into it, from its start (`stream` writes at `bytesWritten`), and counts as streamed bytes do.
                let gathered = bytesWritten
                bytesWritten = 0
                // Unsafe: the staging buffer's base to `stream`, across its waits. Safe: the `gathered` bytes just
                // gathered there, in storage the core owns; nothing else writes it until this returns.
                try await unsafe stream(unsafe UnsafeRawPointer(core.staging.base), count: gathered)
                bytesWritten = gathered
                core.staging.giveBack(gathered)
                progress?.add(entries: 0, bytes: gathered)
                mode = .streaming
                return
            }
            if bytesWritten == expectedSize {
                // Unsafe: the staging buffer's base to `writeWhole`, across its waits. Safe: the `bytesWritten` bytes
                // just gathered there, in storage the core owns; nothing else writes it until this returns.
                try await unsafe writeWhole(unsafe UnsafeRawPointer(core.staging.base), count: bytesWritten)
                core.staging.giveBack(bytesWritten)
                mode = .done
            }
            return
        }
        // Unsafe (both lines): the span's memory as a pointer to `stream`, across its waits. Safe: the span is borrowed
        // for this call, so its `count` bytes stay put until `stream` returns.
        try await unsafe bytes.withLentBytesAsync { lent throws(DiskError) in
            try await unsafe stream(lent.buffer.baseAddress, count: count)
        }
        progress?.add(entries: 0, bytes: count)
        bytesWritten += count
    }

    /// Whether the file's bytes can be written in any order (``write(_:at:)``): so a source whose parts are done in no order needn't keep those that came early.
    ///
    /// Not for a file whose size isn't known, that's gathered first (up to ``ExtractionSettings/stagingCapacity``), that may be stored compressed, or that has a resource
    /// fork; and only on file systems that leave gaps empty until they're written (APFS and HFS+, Linux's own): exFAT and FAT fill all before a write with zeros first.
    /// Ask before anything is written.
    ///
    /// - Returns: Whether it's for ``write(_:at:)`` from now on, and only that; if not, it's for ``write(_:)``. The file isn't made before the first write, so that what's
    ///   there already, and to be replaced, stays until there's something to replace it with.
    public mutating func takesAnyOrder() -> Bool {
        guard mode == .initial, !created, forkSize == 0, let expectedSize, expectedSize > stagingCapacity else { return false }
        if case let .compressed(policy) = storage, policy.allowsFork, Decmpfs.forkFits(size: expectedSize, layout: policy.codec.forkLayout) { return false }
        guard Sys.leavesGaps(core.destination.root) else { return false }
        mode = .streaming
        return true
    }

    /// Writes a part of a file that ``takesAnyOrder()``. Every byte is to be written once: only their number is checked, when the file is finished.
    ///
    /// - Parameters:
    ///   - bytes: The part.
    ///   - offset: Where it goes in the file.
    /// - Throws: ``DiskError/invalidMetadata(_:)`` past the file's size; what writing throws.
    public mutating func write(_ bytes: RawSpan, at offset: Int) async throws(DiskError) {
        precondition(mode == .streaming && policy == nil, "A part of a file that's written in order")
        let count = bytes.byteCount, size = expectedSize ?? 0
        guard offset >= 0, count <= size - offset, bytesWritten + count <= size else {
            throw .invalidMetadata("more contents than the file's size (\(size) bytes), \(core.pathRef.string)")
        }
        try await createFile()
        // Unsafe (both lines): the span's memory as a pointer to `writePlain`, across its wait. Safe: the span is borrowed
        // for this call, so its `count` bytes stay put until `writePlain` returns.
        try await unsafe bytes.withLentBytesAsync { lent throws(DiskError) in
            try await unsafe writePlain(lent.buffer.baseAddress, count: count, at: offset)
        }
        progress?.add(entries: 0, bytes: count)
        bytesWritten += count
    }

    /// Writes the next bytes of the file's resource fork (`com.apple.ResourceFork`), of the size the planner gave
    /// (``Planner/file(_:size:contents:metadata:storage:attachments:extendedAttributes:hardLinked:resourceForkSize:tag:)``).
    ///
    /// The fork's bytes come in order, in one call or several, but in any order with the data's (``write(_:)``): before
    /// it, after it, or between its writes.
    ///
    /// - A fork up to `ExtractionSettings.stagingCapacity` (1 MiB) is gathered in the writer's fork buffer and set in
    ///   one call when the file is finished: after the data, before the quarantine and the file's attributes.
    /// - A larger one is set as it comes, a buffer (1 MiB) at a time, at its offset. If it comes before the data, it
    ///   makes the file, and the data then streams into it.
    ///
    /// Under ``ExistingItemPolicy/skip``, with something kept there, the bytes are taken and not written. A volume that
    /// can't hold the fork (``VolumeShortfalls/filesWithoutResourceForks``) gets the file without it, the bytes taken.
    /// The fork's bytes count in the progress with the data's (``ExtractionProgress/bytes``, when the file is done).
    ///
    /// - Throws: ``DiskError/invalidMetadata(_:)`` past the fork's size (and, when the file is finished, short of it);
    ///   what writing throws.
    public mutating func writeResourceFork(_ bytes: RawSpan) async throws(DiskError) {
        let count = bytes.byteCount
        guard count <= forkSize - forkWritten else {
            throw .invalidMetadata("more resource fork than its size (\(forkSize) bytes), \(core.pathRef.string)")
        }
        guard count > 0 else { return }
        if gathersFork {
            // Skipped already: nothing to keep.
            if result != .skipped {
                if forkWritten == 0 { core.fork.reuse(forkSize) }
                // Unsafe: copies the span's bytes into the fork buffer at `forkWritten`. Safe: `forkWritten + count <=
                // forkSize <= stagingCapacity` (checked above, and `gathersFork`), the buffer's size; the span's buffer
                // is valid inside `withUnsafeBytes`, not empty (`count > 0`), and separate from the core's storage.
                bytes.withUnsafeBytes { buffer in
                    unsafe (core.fork.base + forkWritten).copyMemory(from: buffer.baseAddress!, byteCount: count)
                }
            }
            forkWritten += count
            return
        }
        try await createFile()
        // Skipped, or refused by the volume (counted): the bytes are taken, not written.
        guard result != .skipped, !forkRefused else {
            forkWritten += count
            return
        }
        // Through the fork buffer, set a full buffer at a time: every piece's size is the source's, and exFAT and FAT
        // refuse a first write under 286 bytes (the buffer holds at least that many).
        let capacity = core.forkCapacity
        if forkWritten == 0 { core.fork.reuse(capacity) }
        var offset = 0
        while offset < count {
            let buffered = forkWritten - forkSet
            let take = min(count - offset, capacity - buffered)
            // Unsafe: copies `take` of the span's bytes from `offset` into the fork buffer after the `buffered` bytes
            // there. Safe: `buffered + take <= capacity`, the buffer's size; `offset + take <= count`, the span's; the
            // span's buffer is valid inside `withUnsafeBytes`, not empty (`count > 0`), and separate from the core's
            // storage.
            bytes.withUnsafeBytes { buffer in
                unsafe (core.fork.base + buffered).copyMemory(from: buffer.baseAddress! + offset, byteCount: take)
            }
            offset += take
            forkWritten += take
            if forkWritten - forkSet == capacity || forkWritten == forkSize {
                try await setForkBuffer()
                if forkRefused {
                    forkWritten += count - offset
                    break
                }
            }
        }
        if forkWritten == forkSize { core.fork.giveBack(capacity) }
    }

    /// Sets the fork buffer's bytes (those written since `forkSet`) at `forkSet`, on a lane: a resource fork too big to
    /// gather. A volume that can't hold the fork counts it (`forkRefused`), and the file is kept without it.
    private mutating func setForkBuffer() async throws(DiskError) {
        let count = forkWritten - forkSet
        let set = try await onLane((scratch, descriptor, count, forkSet, forkSize)) { values, _ throws(DiskError) -> Bool in
            let (scratch, descriptor, count, position, size) = values
            // Unsafe: the fork buffer's base to `setResourceFork`. Safe: the `count` bytes `writeResourceFork` copied
            // there (at most its size), in the core's storage, which only this job uses while the writer waits; read
            // during the call. `position + count` is at most the fork's size, at most `UInt32.max` (the planner's
            // check), so the position fits.
            return try unsafe scratch.core.setResourceFork(descriptor, scratch.core.fork.base, count: count, position: position, size: size)
        }
        forkSet = forkWritten
        forkRefused = !set
    }

    /// After the source's last write: checks the size and finishes a streamed file.
    mutating func complete() async throws(DiskError) {
        // Streamed bytes are counted as they're written (skipped or not).
        let counted = mode == .streaming ? bytesWritten : 0
        // Skipped: whatever its source wrote of it (it may have stopped: ``isSkipped``).
        if result == .skipped { mode = .done }
        if forkWritten != forkSize, result != .skipped {
            throw .invalidMetadata("\(forkWritten) bytes of resource fork for a fork of \(forkSize), \(core.pathRef.string)")
        }
        switch mode {
        case .initial:
            guard expectedSize ?? 0 == 0 else {
                throw .invalidMetadata("no contents for a file of \(expectedSize ?? 0) bytes, \(core.pathRef.string)")
            }
            if created {
                // Made by its resource fork (or skipped): an empty data fork, finished as a whole file is.
                if file != nil { unfinished = false }
            } else {
                // Unsafe: a pointer parameter. Safe: `nil` with a count of 0 (an empty file): nothing is read.
                try await unsafe writeWhole(nil, count: 0)
            }
            mode = .done
            try await finishWhole()
        case .staged:
            throw .invalidMetadata("\(bytesWritten) bytes of contents for a file of \(expectedSize ?? 0), \(core.pathRef.string)")
        case .streaming:
            if let expectedSize, bytesWritten != expectedSize {
                throw .invalidMetadata("\(bytesWritten) bytes of contents for a file of \(expectedSize), \(core.pathRef.string)")
            }
            try await finishStream()
            mode = .done
        case .done:
            try await finishWhole()
        }
        // A prepared file is counted when it's made.
        if isPrepared { return }
        // A resource fork counts with the data, when the file is done: in its size, and stored as it is (a forked file
        // is plain), refused by the volume or not.
        if result != .skipped {
            progress?.addFile(bytes: uncountedBytes + forkSize, size: bytesWritten + forkSize, stored: StoredSize(bytes: stored.bytes + forkSize, codecBit: stored.codecBit))
        } else {
            // Something kept there (`ExistingItemPolicy.skip`): done all the same, its bytes with it.
            progress?.add(entries: 1, bytes: max(0, (expectedSize ?? bytesWritten) - counted) + forkSize)
        }
        uncountedBytes = 0
    }

    /// Takes back the writer's prepared files, offered while the source wrote (``PreparedOffers``): into the core, before
    /// this file joins them. If a wait took them they're its to make, and the core's files (none) are this file's batch.
    mutating func reclaimPrepared() {
        guard let offers = offered.take() else { return }
        if let batch = offers.takeBack(writer: writerIndex) {
            swap(&core.prepared, &batch.files)
        } else {
            preparedTaken = true
        }
    }

    /// Closes and removes what a failed file left (and forgets a prepared one: it's never made).
    mutating func abandon() {
        if isPrepared {
            core.prepared.removeLast()
            isPrepared = false
        }
        if let open = file.take() {
            core.abandon(open.release(), directory: directory, leaf: leaf)
        }
        unfinished = nil
    }

    /// Finishes a file written whole, once its source has returned: the one call for its attributes, then `close`.
    private mutating func finishWhole() async throws(DiskError) {
        guard let compressed = unfinished else { return }
        unfinished = nil
        try await finishAndClose(compressed: compressed)
    }

    /// A whole file in memory: compressed here, then made on a lane (or prepared, to be made later with others). It
    /// stays open until `complete()` finishes it (``finishWhole()``).
    private mutating func writeWhole(_ data: UnsafeRawPointer?, count: Int) async throws(DiskError) {
        // The caller's contract: `data` is `count` bytes (the source's span, or the staging buffer; `nil` for none) that
        // stay valid and unchanged until this returns, across its waits.
        let started = timings != nil ? MonotonicClock.now : 0
        // Unsafe: `data` to `prepare`. Safe: the caller's `count` bytes, as above; `prepare` only reads them.
        let form = unsafe core.prepare(data, count: count, storage: storage)
        timings?.add(.compress, since: started)
        if prepares {
            reclaimPrepared()
            // Kept, with its path, in the core's prepared files: made later with others. The writer checked the file is
            // one `prepareFile` takes (one batch at most) and that the arena has room for it.
            // Unsafe: `data` to `prepareFile`. Safe: the caller's `count` bytes (or `nil`), as above, read during the
            // call; `form` is what `prepare` made from them, its bytes still in the core's output.
            unsafe core.prepareFile(
                form, data: data, count: count, directory: directory, leaf: leaf, pathCount: pathCount, metadata: metadata,
                finalMode: finalMode, deferred: deferred, attributes: attributes, identity: identities != nil ? identity : -1
            )
            isPrepared = true
            return
        }
        // Made (or skipped) below, by `writeBatches` or the lane's job: a large resource fork appends to it.
        created = true
        // Unsafe: reads the optional pointer. Safe: only its value, tested for `nil`.
        if case let .batches(policy) = form, let data = unsafe data {
            // Unsafe: `data` to `writeBatches`, across its waits. Safe: the caller's `count` bytes, valid until this
            // function returns, which `writeBatches` does first.
            try await unsafe writeBatches(data, count: count, policy: policy)
            uncountedBytes = count
            return
        }
        // Unsafe: `data` lent to the lane's job. Safe: the caller's `count` bytes, valid until this returns, which it
        // does only after the job (this task waits for it).
        let lent = unsafe Lent(data)
        // Unsafe (the next three): the lent pointer in the job's values. Safe: as above.
        let values = unsafe (scratch, directory, leaf, finalMode, identities, identity, lent, form, count, lanes.slots)
        let opened = try await unsafe onLane(values) { values, _ throws(DiskError) -> (descriptor: Int32, compressed: Bool)? in
            let (scratch, directory, leaf, finalMode, identities, identity, lent, form, count, slots) = unsafe values
            let descriptor = try scratch.core.create(directory: directory, leaf: leaf, mode: finalMode)
            guard descriptor >= 0 else { return nil }
            Self.recordIdentity(descriptor, identities, identity)
            do throws(DiskError) {
                // Unsafe: `data` to `write`. Safe: the caller's `count` bytes (or `nil`), lent above; `form` is what
                // `prepare` made from them, its bytes still in the core's output (nothing has used it since).
                return try unsafe (descriptor, scratch.core.write(descriptor, form: form, data: lent.value, count: count, slots: slots))
            } catch {
                scratch.core.abandon(descriptor, directory: directory, leaf: leaf)
                throw error
            }
        }
        guard let opened else {
            result = .skipped
            return
        }
        file = OwnedDescriptor(adopting: opened.descriptor, kind: .fileBeingWritten)
        unfinished = opened.compressed
        switch form {
        case .inline: result = .inline
        case .fork: result = .resourceFork
        default: result = .plain
        }
        stored = form.stored(count: count)
        uncountedBytes = count
    }

    /// A whole file in memory of more than one batch: each batch compressed here, written on a lane.
    private mutating func writeBatches(_ data: UnsafeRawPointer, count: Int, policy: StoragePolicy) async throws(DiskError) {
        // The caller's contract: `data` is the whole file's `count` bytes, valid and unchanged until this returns.
        let created = try await create()
        guard created >= 0 else {
            result = .skipped
            return
        }
        file = OwnedDescriptor(adopting: created, kind: .fileBeingWritten)
        let chunkCount = (count + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
        core.reserveTable(chunks: chunkCount, layout: policy.codec.forkLayout)
        var forkOffset = policy.codec.forkLayout.dataStart(chunks: chunkCount)
        var chunk = 0
        let scratch = scratch
        while chunk < chunkCount {
            let end = min(chunkCount, chunk + Decmpfs.batchChunks)
            let started = timings != nil ? MonotonicClock.now : 0
            // Unsafe: `data` to `compressBatch`. Safe: the whole file's `count` bytes; `chunk..<end` are at most 16 of
            // its `chunkCount` chunks, and the table was reserved for all of them above.
            let written = unsafe core.compressBatch(data, count: count, chunks: chunk..<end, forkOffset: forkOffset, policy: policy)
            timings?.add(.compress, since: started)
            try await onLane((scratch, created, written, forkOffset)) { values, _ throws(DiskError) in
                let (scratch, created, written, position) = values
                // Unsafe: the output's base to `setAttribute`. Safe: the `written` bytes `compressBatch` just put
                // there, in the core's storage, which only this job uses while the writer waits; read during the call.
                try unsafe scratch.core.setAttribute(created, Decmpfs.resourceFork, scratch.core.output.base, count: written, position: position)
            }
            forkOffset += written
            chunk = end
        }
        // Unsafe: `data` lent to the lane's job. Safe: the whole file's `count` bytes, valid until this returns, which
        // it does only after the job.
        let lent = unsafe Lent(data)
        let end = forkOffset
        // Unsafe (both): the lent pointer in the job's values. Safe: as above.
        let compressed = try await unsafe onLane((scratch, created, end, count, policy, lent)) { values, _ throws(DiskError) -> Bool in
            let (scratch, created, end, count, policy, lent) = unsafe values
            // Unsafe: `data` to `finishFork`. Safe: lent above, read during the call; the table was reserved above,
            // every chunk's entry stored by the batches.
            return try unsafe scratch.core.finishFork(created, end: end, size: count, policy: policy, data: lent.value)
        }
        // Finished by `complete()` (as `writeWhole`).
        unfinished = compressed
        result = compressed ? .resourceFork : .plain
        stored = compressed ? .fork(policy.codec.forkLayout.forkCount(end: end), policy.codec) : .plain(count)
    }

    // MARK: Streaming

    /// Creates the file for writes as they come (a streamed data fork, or a resource fork too big to gather), unless
    /// it's made already; `result` is `.skipped` if something is kept there.
    private mutating func createFile() async throws(DiskError) {
        guard !created else { return }
        let made = try await create()
        created = true
        if made < 0 {
            result = .skipped
            return
        }
        file = OwnedDescriptor(adopting: made, kind: .fileBeingWritten)
    }

    private mutating func openStream(first: RawSpan) async throws(DiskError) {
        try await createFile()
        guard result != .skipped else { return }
        if case let .compressed(policy) = storage, let size = expectedSize, Decmpfs.forkFits(size: size, layout: policy.codec.forkLayout), policy.allowsFork,
           !policy.skips(size: size, first: first.extracting(first: min(first.byteCount, 8))) {
            self.policy = policy
            let chunkCount = (size + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
            core.reserveTable(chunks: chunkCount, layout: policy.codec.forkLayout)
            forkOffset = policy.codec.forkLayout.dataStart(chunks: chunkCount)
        }
    }

    /// Writes `count` bytes at `offset` of the open file as they are, on a lane.
    private mutating func writePlain(_ data: UnsafeRawPointer?, count: Int, at offset: Int) async throws(DiskError) {
        // Unsafe: reads the optional pointer. Safe: only its value, tested for `nil`.
        guard result != .skipped, let data = unsafe data, count > 0 else { return }
        // Unsafe: `data` lent to the lane's job. Safe: the caller's `count` bytes, valid until this returns, which
        // it does only after the job.
        let lent = unsafe Lent(data)
        // Unsafe (both): the lent pointer in the job's values. Safe: as above.
        try await unsafe onLane((scratch, descriptor, offset, lent, count, lanes.slots)) { values, _ throws(DiskError) in
            let (scratch, descriptor, offset, lent, count, slots) = unsafe values
            // Unsafe: `data` to `writeMeasured`. Safe: lent above; read during the call.
            try unsafe FileIO.writeMeasured(descriptor, lent.value, count: count, at: offset, path: scratch.core.pathRef, slots: slots)
        }
    }

    private mutating func stream(_ data: UnsafeRawPointer?, count: Int) async throws(DiskError) {
        // The caller's contract: `data` is `count` bytes (the source's span) that stay valid until this returns, across
        // its waits.
        // Unsafe: reads the optional pointer. Safe: only its value, tested for `nil`.
        guard result != .skipped, let data = unsafe data, count > 0 else { return }
        // Unsafe: `data` to `writePlain`. Safe: the caller's, as here.
        guard let policy else { return try await unsafe writePlain(data, count: count, at: bytesWritten) }
        let size = expectedSize! // Compressed streams have a size (`openStream`).
        var offset = 0
        while offset < count {
            let chunkStart = chunkIndex * Decmpfs.chunkSize
            let need = min(Decmpfs.chunkSize, size - chunkStart)
            if partial == 0, count - offset >= need {
                // A whole chunk in the caller's bytes: compressed from them.
                // Unsafe: `data + offset` to `compressChunk`. Safe: `need` bytes from there are within the caller's
                // `count` (`count - offset >= need`, just tested), and `need` is at most a chunk.
                unsafe compressChunk(unsafe data + offset, count: need, policy: policy)
                offset += need
            } else {
                let take = min(need - partial, count - offset)
                // Unsafe: copies `take` of the caller's bytes into the chunk buffer at `partial`. Safe: `take <= count
                // - offset`, within the caller's bytes; `partial + take <= need <= chunkSize`, the buffer's size
                // (the core's own storage, apart from the caller's).
                unsafe (core.chunk.base + partial).copyMemory(from: data + offset, byteCount: take)
                partial += take
                offset += take
                guard partial == need else { continue }
                // Unsafe: the chunk buffer's base to `compressChunk`. Safe: the `need` bytes gathered there (`partial
                // == need`), in the core's storage, which `compressChunk` reads but doesn't write.
                unsafe compressChunk(unsafe UnsafeRawPointer(core.chunk.base), count: need, policy: policy)
                partial = 0
            }
            if chunkIndex - batchStart == Decmpfs.batchChunks { try await flushBatch() }
        }
    }

    private mutating func compressChunk(_ data: UnsafeRawPointer, count: Int, policy: StoragePolicy) {
        let started = timings != nil ? MonotonicClock.now : 0
        // Unsafe: stores chunk `chunkIndex`'s entry in the table. Safe: `openStream` reserved the table of the expected
        // size's chunks, and `write` refuses bytes past that size, so `chunkIndex` is one of them.
        unsafe policy.codec.forkLayout.storeEntry(core.table.base, index: chunkIndex, offset: forkOffset + batchBytes)
        // Unsafe: the chunk and the output at `batchBytes` to `compress`. Safe: `data` is the caller's `count` bytes,
        // a chunk at most (`stream`); a batch is flushed at 16 chunks, so `batchBytes` is at most 15 chunks of a chunk
        // and one byte, leaving the chunk and one byte `compress` needs within `outputCapacity`.
        batchBytes += unsafe core.encoders.compress(data, count: count, into: core.output.base + batchBytes, policy: policy)
        chunkIndex += 1
        timings?.add(.compress, since: started)
    }

    private mutating func flushBatch() async throws(DiskError) {
        guard batchBytes > 0 else { return }
        try await onLane((scratch, descriptor, batchBytes, forkOffset)) { values, _ throws(DiskError) in
            let (scratch, descriptor, count, position) = values
            // Unsafe: the output's base to `setAttribute`. Safe: the batch's `count` bytes, written there by
            // `compressChunk`, in the core's storage, which only this job uses while the writer waits; read during the
            // call.
            try unsafe scratch.core.setAttribute(descriptor, Decmpfs.resourceFork, scratch.core.output.base, count: count, position: position)
        }
        forkOffset += batchBytes
        batchBytes = 0
        batchStart = chunkIndex
    }

    private mutating func finishStream() async throws(DiskError) {
        guard result != .skipped else { return }
        guard let policy else {
            try await finishAndClose(compressed: false)
            result = .plain
            stored = .plain(bytesWritten)
            return
        }
        try await flushBatch()
        let scratch = scratch, descriptor = descriptor, end = forkOffset, size = bytesWritten
        // The table (`openStream` reserved the expected size's entries, which `bytesWritten` equals here: `complete`
        // checked; every chunk's stored), then the header, or, if the fork doesn't pay, the file rewritten plain.
        let pays = try await onLane((scratch, descriptor, end, size, policy)) { values, _ throws(DiskError) -> Bool in
            let (scratch, descriptor, end, size, policy) = values
            return try scratch.core.finishStreamedFork(descriptor, end: end, size: size, policy: policy)
        }
        if !pays { try await lanes.unpack(descriptor, size: size, codec: policy.codec, scratch: scratch, timings: timings) }
        try await finishAndClose(compressed: pays)
        result = pays ? .resourceFork : .plain
        stored = pays ? .fork(policy.codec.forkLayout.forkCount(end: end), policy.codec) : .plain(size)
    }
}

extension FileSystemLanes {
    /// Rewrites the open file `descriptor` (`size` bytes, its fork of `codec` chunks, the table written) plain, a batch of
    /// chunks at a time: each read back on a lane, decompressed here (CPU work, outside the lanes), and written on a
    /// lane; then the fork removed. Errors name the scratch's path.
    nonisolated(nonsending) func unpack(_ descriptor: Int32, size: Int, codec: DiskCodec, scratch: WriterScratch, timings: WorkTimings?) async throws(DiskError) {
        let chunkCount = (size + Decmpfs.chunkSize - 1) / Decmpfs.chunkSize
        // Unsafe: the unpacker lent to the lanes' jobs. Safe: the scratch's own, used by this writer and, while it waits
        // for each job, by that job only.
        let unpacker = unsafe Lent(scratch.core.forkUnpacker)
        var first = 0
        while first < chunkCount {
            let count = min(ForkUnpacker.batchChunks, chunkCount - first), batch = first
            let started = timings != nil ? MonotonicClock.now : 0
            // Unsafe (both): the lent unpacker in the job's values. Safe: as above.
            try await unsafe run((unpacker, descriptor, batch, count, codec, scratch)) { values, _ throws(DiskError) in
                let (unpacker, descriptor, batch, count, codec, scratch) = unsafe values
                try unsafe unpacker.value.read(descriptor, first: batch, count: count, layout: codec.forkLayout, path: scratch.core.pathRef)
            }
            timings?.add(.wait, since: started)
            let decompressing = timings != nil ? MonotonicClock.now : 0
            try unsafe unpacker.value.decompress(first: batch, count: count, size: size, codec: codec, path: scratch.core.pathRef)
            timings?.add(.compress, since: decompressing)
            let writing = timings != nil ? MonotonicClock.now : 0
            // Unsafe (both): the lent unpacker in the job's values. Safe: as above.
            try await unsafe run((unpacker, descriptor, batch, count, size, scratch)) { values, _ throws(DiskError) in
                let (unpacker, descriptor, batch, count, size, scratch) = unsafe values
                try unsafe unpacker.value.write(descriptor, first: batch, count: count, size: size, path: scratch.core.pathRef)
            }
            timings?.add(.wait, since: writing)
            first += count
        }
        // Unsafe (both): the lent unpacker in the job's values. Safe: as above.
        try await unsafe run((unpacker, descriptor, scratch)) { values, _ throws(DiskError) in
            let (unpacker, descriptor, scratch) = unsafe values
            try unsafe unpacker.value.removeFork(descriptor, path: scratch.core.pathRef)
        }
    }
}

/// A compressed piece's last writes in its turn (`Writer.writeCompressedPiece`): fork offsets and byte counts. At file
/// scope, not in the generic writer, so the lane's job body that reads it names no generic type (which would capture
/// the type's metadata, an allocation).
private struct PieceWrites {
    var position: Int
    var head: Int
    var inPlace: Int
    var batch: Int
    var table: Int
    var tablePosition: Int
    var written: Int
}

// MARK: - The writers

/// A writer (a child task of the extraction): takes jobs from the queue and writes files. Owns its scratch, made on its
/// first job (a writer that gets none, in an extraction of a few files, allocates nothing) and kept for the rest.
/// It suspends only where a thread would have blocked: for a job, a file system lane's work, and a fork's turn.
@safe
struct Writer<Source: ContentSource>: ~Copyable {
    let context: ExtractionContext<Source>
    /// The scratch: `nil` until the first job.
    var scratch: WriterScratch?
    let slot: ExtractionProgress.Slot?
    let index: Int
    /// This writer's part of the extraction's path buffers (``WriterCore/pathCapacity`` bytes): `pop` copies each
    /// job's path here, and the core names files from it.
    let pathBuffer: UnsafeMutableRawPointer
    /// The prepared files on their way to a lane (``PreparedBatch``): made on first use, and again after a wait took them.
    var batch: PreparedBatch?

    init(_ context: ExtractionContext<Source>, index: Int) {
        self.context = context
        // Unsafe: a pointer into the context's path storage, kept. Safe: writer `index`'s `pathCapacity` bytes of
        // the `writers * pathCapacity` there (`index < writers`: `Extraction.run` starts that many); the storage
        // lives as long as the context, which this writer holds.
        unsafe pathBuffer = context.writerPaths.base + index * WriterCore.pathCapacity
        scratch = nil
        slot = context.options.progress?.slot(index + 1)
        self.index = index
        batch = nil
    }

    var timings: WorkTimings? { context.timings }

    /// The scratch, made on first use.
    mutating func ownScratch() -> WriterScratch {
        if let scratch { return scratch }
        // Unsafe: the path buffer's pointer to the core's initializer, which keeps it. Safe: `pathCapacity` bytes within
        // `context.writerPaths` (`init`), which is passed along for the core to keep alive.
        let options = context.options
        let made = unsafe WriterScratch(WriterCore(
            context.destination, stagingCapacity: options.stagingCapacity, path: pathBuffer, in: context.writerPaths,
            preparedFiles: options.preparedFiles, preparedBytes: options.preparedBytes
        ))
        scratch = made
        return made
    }

    /// The batch, made on first use.
    mutating func ownBatch() -> PreparedBatch {
        if let batch { return batch }
        let options = context.options
        let files = PreparedFiles(
            largestFile: WriterCore.largestPreparedFile(stagingCapacity: options.stagingCapacity), fileLimit: options.preparedFiles,
            byteLimit: options.preparedBytes
        )
        let made = PreparedBatch(files, slot: slot)
        batch = made
        return made
    }

    /// Writes jobs until the queue is closed and empty. After a failure (or cancellation) it still takes every job,
    /// skipping the work, so every content reference is released and the planner's pushes land.
    ///
    /// Small whole files are prepared (compressed) one after another and made together in one lane's job
    /// (``PreparedFiles``): when the writer has prepared as many as it keeps, when the queue has no job ready, and before
    /// any other job (whose waits mustn't depend on files it holds). While a prepared file's source writes, the files
    /// held are offered to whatever waits for one of them (``PreparedOffers``).
    ///
    /// - Parameter start: Starts another writer: called when a job is taken and no writer waits for the next (for each of
    ///   ``JobQueue/Taken/starts``), before the job's work, which may wait for a later job's writer.
    nonisolated(nonsending) mutating func run(starting start: () -> Void) async {
        let source = context.source
        while true {
            // Unsafe (both): the path buffer's pointer to `tryPop` and `pop`, which write a job's path and a NUL there.
            // Safe: this writer's own `pathCapacity` bytes (`init`), all they need; no one else writes them, and the
            // context keeps them allocated across the wait.
            var next = hasPrepared ? unsafe context.queue.tryPop(pathInto: pathBuffer) : nil
            if next == nil {
                await makePrepared()
                next = unsafe await context.queue.pop(pathInto: pathBuffer)
            }
            guard let taken = next else { break }
            // After a stop, the writers running skip what's queued.
            if !context.isStopped {
                for _ in taken.starts {
                    start()
                }
            }
            let job = taken.job, pathCount = taken.pathCount
            var made = false
            if !context.isStopped {
                switch job.kind {
                case .file:
                    if job.sequence >= 0, let states = context.jobStates, !states.start(job.sequence) {
                        // Superseded by a later entry at the same item (`.keepLast`): skipped, done as far as progress
                        // goes.
                        // The data and the fork, saturating as the planner's sum does (both are an archive's claims).
                        slot?.add(entries: 1, bytes: max(0, job.size).addingSaturating(max(0, job.count)))
                    } else {
                        let prepares = preparesFile(job)
                        // Made first: the arena hasn't room for this one, or this one isn't prepared (it may wait).
                        if !prepares || !fitsPrepared(job.size) { await makePrepared() }
                        switch await writeFile(job, pathCount: pathCount, prepares: prepares) {
                        case .made: made = true
                        case .notMade: context.noteNotMade(job.order)
                        case .parked:
                            // Its state is `parked` (not finished): the planner queues it again.
                            source.release(job.contents)
                            continue
                        case .prepared:
                            // Its bytes are copied: released now. Its state is finished once it's made.
                            source.release(job.contents)
                            if preparedIsFull { await makePrepared() }
                            continue
                        }
                    }
                case .piece:
                    await makePrepared()
                    await writePiece(job)
                case .sparsePiece:
                    await makePrepared()
                    await writeSparsePiece(job)
                }
            } else if job.kind != .file {
                await makePrepared()
                // Mark the file failed, so later pieces don't wait for this one's turn.
                context.largeFiles[job.largeFile].failTurns()
                await pieceDone(job.largeFile)
            }
            // Skipped (stopped, superseded) or written: a later entry waiting for it goes on.
            if job.sequence >= 0 { context.jobStates?.finish(job.sequence, made: made) }
            source.release(job.contents)
            for index in 0..<job.bridge.count {
                source.release(job.bridge[index].contents)
            }
        }
    }

    enum FileOutcome { case made, notMade, prepared, parked }

    /// Keeps a file its source deferred for the planner (``ParkedJob``): its path's bytes copied from this writer's
    /// buffer (its own path: `pathCount` bytes, the earlier item's after it not needed), its state `parked`.
    private func park(_ job: WriteJob<Source.Contents>, pathCount: Int) {
        let count = job.asidePath > 0 ? job.asidePath - 1 : pathCount
        // Unsafe: a buffer over the path's bytes in this writer's buffer. Safe: `pop` wrote `count` bytes of the job's
        // own path there, unchanged until the next job; copied into the array before this returns.
        let path = unsafe [UInt8](UnsafeRawBufferPointer(start: pathBuffer, count: count))
        let parked = ParkedJob(
            order: job.order, sequence: job.sequence, directory: job.directory, leaf: job.leaf, size: job.size, metadata: job.metadata,
            storage: job.storage, deferred: job.deferred, tag: job.tag, identity: job.identity, resourceForkSize: job.count,
            attributes: job.attributes, path: path
        )
        context.parked.withLock { $0.append(parked) }
        // After it's listed: whatever waited for it goes on (``JobStates/park(_:)``), and a later entry superseding it
        // finds it parked.
        if job.sequence >= 0 { context.jobStates?.park(job.sequence) }
    }

    /// Writes a file, or with `prepares` prepares it (``PreparedFiles``): made later, by `makePrepared()`.
    private nonisolated(nonsending) mutating func writeFile(_ job: WriteJob<Source.Contents>, pathCount: Int, prepares: Bool) async -> FileOutcome {
        if job.after >= 0, await !setAside(job) { return .notMade }
        var outcome = FileOutcome.notMade
        let scratch = ownScratch()
        var output = FileOutput(
            scratch: scratch, lanes: context.lanes, timings: timings, progress: slot, directory: job.directory,
            leaf: job.leaf, pathCount: job.asidePath > 0 ? job.asidePath - 1 : pathCount, size: job.size >= 0 ? job.size : nil, metadata: job.metadata,
            storage: job.storage, deferred: job.deferred, attributes: job.attributes, stagingCapacity: context.options.stagingCapacity,
            writerIndex: index, identities: job.identity >= 0 ? context.identities : nil, identity: job.identity, prepares: prepares,
            resourceForkSize: job.count
        )
        if prepares, await offerPrepared() { output.offered = context.offers }
        do throws(EntryError<Source.Failure>) {
            let started = timings != nil ? MonotonicClock.now : 0
            try await context.source.write(job.contents, to: &output)
            output.reclaimPrepared()
            timings?.add(.produce, since: started)
            do throws(DiskError) {
                try await output.complete()
            } catch {
                throw .disk(error)
            }
            if output.isPrepared {
                outcome = .prepared
            } else {
                context.counters.count(output.result, bytes: output.bytesWritten, resourceFork: output.forkSize)
                outcome = output.result != .skipped ? .made : .notMade
                // Made all the same, without what couldn't be set.
                if let failure = output.attributesFailure { context.fail(.disk(failure), path: scratch.core.pathRef.string, tag: job.tag) }
            }
        } catch {
            output.reclaimPrepared()
            output.abandon()
            if case .disk(.deferred) = error {
                // Removed, as a failed file is, but parked instead of failed: the planner queues it again. Bytes
                // streamed were counted as they were written; they're counted again then.
                if output.mode == .streaming { slot?.add(entries: 0, bytes: -output.bytesWritten) }
                park(job, pathCount: pathCount)
                outcome = .parked
            } else {
                context.fail(error, path: scratch.core.pathRef.string, tag: job.tag)
            }
        }
        // A wait took the files offered: they're its to make, and the next ones go in a new batch.
        if output.preparedTaken { batch = nil }
        if outcome == .prepared { scratch.core.prepared.setLast(sequence: job.sequence, order: job.order, tag: job.tag) }
        return outcome
    }

    // MARK: Prepared files

    /// Whether the writer has prepared files to make.
    private var hasPrepared: Bool {
        guard let scratch else { return false }
        return !scratch.core.prepared.isEmpty
    }

    /// Whether the writer has prepared as many files as it keeps.
    private var preparedIsFull: Bool {
        guard let scratch else { return false }
        return scratch.core.prepared.isFull
    }

    private func fitsPrepared(_ size: Int) -> Bool {
        scratch.map { $0.core.prepared.fits(size: size) } ?? true
    }

    /// Whether a file is prepared and made later with others: a whole file of known size the core takes
    /// (`WriterCore.largestPreparedFile`), with no earlier item to set aside first (that waits) and no resource fork.
    private func preparesFile(_ job: WriteJob<Source.Contents>) -> Bool {
        job.size >= 0 && job.size <= WriterCore.largestPreparedFile(stagingCapacity: context.options.stagingCapacity)
            && job.after < 0 && job.asidePath == 0 && job.count == 0
    }

    /// Makes the prepared files in one lane's job (``FileSystemLanes``), and waits for them.
    private nonisolated(nonsending) mutating func makePrepared() async {
        guard hasPrepared, let scratch else { return }
        let batch = ownBatch()
        swap(&scratch.core.prepared, &batch.files)
        let started = timings != nil ? MonotonicClock.now : 0
        // The job never throws: each file's failure is recorded as it happens.
        _ = try? await context.lanes.run((context as any PreparedMaking, batch)) { values, core throws(DiskError) in
            values.0.make(values.1, core: &core)
        }
        // The arena, emptied, back to the core: the batch's own is then never made.
        swap(&scratch.core.prepared, &batch.files)
        timings?.add(.wait, since: started)
    }

    /// Before a prepared file's source writes (which may wait, for anything): offers the files this writer holds
    /// prepared to whatever may wait for one of them (``PreparedOffers``), or makes them now if something already does.
    ///
    /// - Returns: Whether they're offered (``FileOutput/reclaimPrepared()`` takes them back).
    private nonisolated(nonsending) mutating func offerPrepared() async -> Bool {
        guard let offers = context.offers, let states = context.jobStates, hasPrepared, let scratch else { return false }
        let batch = ownBatch()
        swap(&scratch.core.prepared, &batch.files)
        if offers.offer(batch, writer: index, isWaited: states.isWaited) { return true }
        swap(&scratch.core.prepared, &batch.files)
        await makePrepared()
        return false
    }

    /// Makes `batch`'s files with `core` (a lane's); then finishes their states, counts them, and forgets them. After a
    /// stop, the rest are skipped (not made); a file that fails is removed and its failure recorded with its own path
    /// and tag, and the others go on as the settings say.
    fileprivate static func make(_ batch: PreparedBatch, context: ExtractionContext<Source>, core: inout WriterCore) {
        let slot = batch.slot
        let count = batch.files.count
        for index in 0..<count {
            if context.isStopped { continue }
            do throws(DiskError) {
                var failure: DiskError?
                let stored = try core.makePrepared(batch.files, index, identities: context.identities, failure: &failure)
                batch.files.setStored(index, stored)
                // Made all the same, without what couldn't be set.
                if let failure { context.fail(.disk(failure), path: batch.files.path(index), tag: batch.files.items[index].tag) }
            } catch {
                context.fail(.disk(error), path: batch.files.path(index), tag: batch.files.items[index].tag)
            }
        }
        for index in 0..<count {
            let item = batch.files.items[index]
            if let stored = item.stored {
                context.counters.count(stored, bytes: item.size)
                if stored != .skipped {
                    slot?.addFile(bytes: item.size, size: item.size, stored: item.storedSize)
                } else {
                    // Something kept there: done all the same, its bytes with it; nothing stored.
                    slot?.add(entries: 1, bytes: item.size)
                }
            }
            let made = item.stored.map { $0 != .skipped } ?? false
            if !made { context.noteNotMade(item.order) }
            if item.sequence >= 0 { context.jobStates?.finish(item.sequence, made: made) }
        }
        batch.files.removeAll()
    }

    /// A file that replaces an earlier one at the same item (`.keepLast`): waits for the earlier job (it was popped
    /// before this one, so a writer has it or is done with it), then sets its item aside through this file's own
    /// spelling, on a lane: removed, or kept under a hidden name for the links to it. `false` if the extraction stopped
    /// or the move failed (recorded).
    private nonisolated(nonsending) func setAside(_ job: WriteJob<Source.Contents>) async -> Bool {
        let outcome = await context.waitForJob(job.after)
        if outcome == .stopped || context.isStopped { return false }
        guard outcome == .made else { return true }
        let context = context
        // Unsafe: the earlier item's path and the job's, C strings in this writer's path buffer, lent to the lane's job.
        // Safe: `pop` wrote the job's path, a NUL, the earlier path (`job.asidePath` on), and a NUL there; nothing
        // changes the buffer until the next job, and this task waits for the job.
        let earlier = unsafe Lent(pathBuffer.advanced(by: job.asidePath).assumingMemoryBound(to: CChar.self))
        let path = unsafe Lent(PathRef(cString: pathBuffer.assumingMemoryBound(to: CChar.self)))
        do throws(DiskError) {
            // Unsafe (both): the lent paths in the job's values. Safe: as above.
            try await unsafe context.lanes.run((context.destination, context.probe, earlier, path, job.after, job.hide)) { values, _ throws(DiskError) in
                let (destination, probe, earlier, path, after, hide) = unsafe values
                // Unsafe: `earlier` and `path` to `setAside`. Safe: as above, read during the call.
                try unsafe destination.setAside(destination.root, earlier.value, sequence: after, hidden: hide, probe: probe, path: path.value)
            }
        } catch {
            context.fail(.disk(error), path: unsafe path.value.string, tag: job.tag)
            return false
        }
        return true
    }

    // MARK: Pieces of large files

    /// Writes one piece of a large file.
    ///
    /// Plain, a piece is one `pwrite` at its offset, in its turn (pieces in order). Compressed, pieces go into the fork in order (chunk
    /// offsets are cumulative), but they compress in parallel, before their turn: each chunk's output moves back over
    /// the piece's own consumed input (no other job reads those bytes), so a piece needs no memory of its own and its
    /// turn is only the writes: one lane's job, which passes the turn on itself (no wait for the writer to be scheduled
    /// again). If output would reach input not yet compressed, the rest is compressed after the turn, a batch at a time.
    ///
    /// A chunk may start in earlier pieces (the job's bridge). A piece only overwrites input before its last chunk's
    /// end, so the bridges' bytes are intact. Whether compressing paid is decided on the whole file when the last piece
    /// is written (``finishLargeFile(_:)``): a fork that doesn't pay is read back into a plain file.
    private nonisolated(nonsending) mutating func writePiece(_ job: WriteJob<Source.Contents>) async {
        let state = context.largeFiles[job.largeFile]
        do throws(DiskError) {
            try await writePiece(job, state)
        } catch {
            let context = context
            state.fail(error) { context.fail(.disk($0), path: state.pathRef.string, tag: state.tag) }
        }
        slot?.add(entries: 0, bytes: job.count + job.bridgedBytes)
        await pieceDone(job.largeFile)
    }

    /// Writes a sparse file's next stored bytes where its map puts them, in their turn, with the holes before them; the last
    /// ends the file at its size.
    private nonisolated(nonsending) mutating func writeSparsePiece(_ job: WriteJob<Source.Contents>) async {
        let state = context.largeFiles[job.largeFile]
        do throws(DiskError) {
            if await state.waitForTurn(job.piece) != nil {
                var written = false
                defer {
                    // As for a plain piece: a failure fails the file first, so the next piece sees that rather than its turn.
                    if !written { state.failTurns() }
                    state.passTurn(forkOffset: nil)
                }
                if job.count > 0 {
                    // Unsafe: the address of the piece's bytes, lent to the lanes' jobs. Safe: `job.count` bytes
                    // (`pieceBase` checked) that the job holds until `run` releases them, after this returns.
                    let lent = try unsafe Lent(UnsafeRawPointer(Self.pieceBase(context.source, job.contents, count: job.count)))
                    var done = 0
                    while done < job.count, !context.isStopped {
                        // Unsafe (both): the lent bytes in the job's values. Safe: as above.
                        done += try await unsafe context.lanes.run((state, lent, done, job.count - done, context.lanes.slots)) { values, _ throws(DiskError) in
                            let (state, lent, start, count, slots) = unsafe values
                            // Unsafe: an address in the piece. Safe: `start` is within it, with `count` bytes after.
                            return try unsafe state.writeRuns(lent.value + start, count: count, slots: slots)
                        }
                        if let end = state.punchEnd {
                            while !context.isStopped, try await context.lanes.run((state, end), { values, _ throws(DiskError) in
                                values.0.punchHoles(through: values.1, limit: LargeFile.punchesPerJob)
                            }) {}
                        }
                    }
                }
                if job.fileOffset + job.count == state.size, state.needsEnd {
                    while !context.isStopped, try await context.lanes.run(state, { state, _ throws(DiskError) in try state.endSparse() }) {}
                }
                written = true
            }
        } catch {
            let context = context
            state.fail(error) { context.fail(.disk($0), path: state.pathRef.string, tag: state.tag) }
        }
        slot?.add(entries: 0, bytes: job.count)
        await pieceDone(job.largeFile)
    }

    /// The address of a piece's bytes, which stay put until its last release (``ContentSource/withPiece(_:_:)``).
    private static func pieceBase(_ source: Source, _ contents: Source.Contents, count: Int) throws(DiskError) -> UnsafeMutableRawPointer {
        // Unsafe: the piece's address escapes `withPiece`'s closure (and the span's own, below). Safe: `PieceSource`'s
        // contract keeps the bytes at this address until the piece's last release, and `Writer.run` releases a job's
        // piece and its bridge's only after the job's work; at least `count > 0` bytes are there (checked): not `nil`.
        try unsafe source.withPiece(contents) { span throws(DiskError) -> UnsafeMutableRawPointer in
            guard span.byteCount >= count, count > 0 else { throw .invalidMetadata("a piece shorter than its count") }
            return span.withUnsafeMutableBytes { $0.baseAddress! }
        }
    }

    private nonisolated(nonsending) mutating func writePiece(_ job: WriteJob<Source.Contents>, _ state: LargeFile) async throws(DiskError) {
        let pieceStart = job.fileOffset
        // Unsafe: the address of the piece's bytes, kept in `data`. Safe: `job.count` bytes (`pieceBase` checked) that
        // the job holds, at that address, until `run` releases its contents after this returns.
        let data = try unsafe Self.pieceBase(context.source, job.contents, count: job.count)
        // An earlier piece failed (reported as itself): nothing to write or report.
        if state.progress.failed { return }
        guard let policy = state.policy else {
            // Plain: each piece writes its own range, one at a time in order. APFS serializes one file's writes, and
            // writers taking turns at the lock (and extending the file out of order) cost 40% more than one writer.
            let turnStarted = timings != nil ? MonotonicClock.now : 0
            guard await state.waitForTurn(job.piece) != nil else { return } // An earlier piece failed.

            timings?.add(.turn, since: turnStarted)
            // Unsafe: the piece's bytes lent to the lane's job. Safe: `job.count` bytes the job holds until `run`
            // releases them, after this returns, which it does only after the job.
            let lent = unsafe Lent(UnsafeRawPointer(data))
            // Unsafe (both): the lent bytes in the job's values. Safe: as above.
            try await unsafe context.lanes.run((state, lent, job.count, pieceStart, context.lanes.slots)) { values, _ throws(DiskError) in
                let (state, lent, count, pieceStart, slots) = unsafe values
                // The turn passes on as soon as the write is done; a failure fails the file first, so the next piece sees
                // that rather than its turn.
                var written = false
                defer {
                    if !written { state.failTurns() }
                    state.passTurn(forkOffset: nil)
                }
                // Unsafe: the piece's bytes to `writeMeasured`. Safe: lent above; read during the call.
                try unsafe FileIO.writeMeasured(state.descriptor, lent.value, count: count, at: pieceStart, path: state.pathRef, slots: slots)
                written = true
            }
            return
        }
        let scratch = ownScratch()
        // Unsafe: `data` to `writeCompressedPiece`, which reads and overwrites it across its waits. Safe: the piece's
        // `job.count` bytes, held until `run` releases them after this returns. It overwrites only bytes before its last
        // chunk's end; a later job that bridges this piece reads only the tail after that.
        try await unsafe Self.writeCompressedPiece(job, state, data, policy: policy, scratch: scratch, context: context, timings: timings)
    }

    /// A compressed piece: compressed in place, then written in its turn.
    private nonisolated(nonsending) static func writeCompressedPiece(
        _ job: WriteJob<Source.Contents>, _ state: LargeFile, _ data: UnsafeMutableRawPointer, policy: StoragePolicy,
        scratch: WriterScratch, context: ExtractionContext<Source>, timings: WorkTimings?
    ) async throws(DiskError) {
        // The caller's contract: `data` is the piece's `job.count` bytes, file offsets `pieceStart..<pieceEnd`, held by
        // the job until after this returns (across the waits here). The chunks worked on are `firstChunk..<endChunk`:
        // all end at or before `pieceEnd`, and only the first may start before `pieceStart` (in the bridge's pieces).
        let size = state.size
        let chunkSize = Decmpfs.chunkSize
        let pieceStart = job.fileOffset, pieceEnd = job.fileOffset + job.count
        let firstChunk = pieceStart / chunkSize
        let endChunk = pieceEnd == size ? state.chunkCount : pieceEnd / chunkSize
        // Unsafe: the output storage's base pointer, kept for this call. Safe: `outputCapacity` bytes (18 chunks of a
        // chunk and one byte, and more) that the core owns, and the writer's scratch outlives the call.
        let out = unsafe scratch.core.output.base
        var head = 0 // Compressed bytes in `output`, before the in-place ones.
        var sizes = 0 // Chunk sizes recorded in `table`.
        var chunk = firstChunk
        // The piece's part of the table: the Apple codecs' 4-byte entries (a size each, made offsets before the write,
        // and the end after the last piece's), or the Resource Manager's 8-byte pairs (the size in each pair's second
        // word, the offset stored before the write).
        let layout = policy.codec.forkLayout
        let entrySize = layout == .offsets ? 4 : 8, sizeOffset = layout == .offsets ? 0 : 4
        scratch.core.reserveTable(chunks: endChunk - firstChunk, layout: layout)
        // Unsafe: the table storage's base pointer, kept for this call. Safe: at least `tableCapacity(chunks:)` of the
        // piece's chunks (`(chunks + 1) * 4` bytes, or more than `chunks * 8`), just reserved, storage the core owns
        // (nothing reserves again during the call).
        let table = unsafe scratch.core.table.base

        func record(_ count: Int) {
            // Unsafe: stores a chunk's size in the table. Safe: called once per chunk of `firstChunk..<endChunk`, so
            // `sizes` is under `endChunk - firstChunk`: its entry is within the room reserved just above.
            unsafe table.storeBytes(of: UInt32(count).littleEndian, toByteOffset: sizes * entrySize + sizeOffset, as: UInt32.self)
            sizes += 1
        }
        /// Compresses chunk `index`, which starts in this piece, into `destination`.
        func compress(_ index: Int, into destination: UnsafeMutableRawPointer) -> Int {
            let start = index * chunkSize
            let end = min(start + chunkSize, size)
            // Unsafe: the chunk within the piece and `destination` to `compress`. Safe: `pieceStart <= start` (only the
            // head chunk, compressed below, starts before) and `end <= pieceEnd`, so its `end - start` bytes (a chunk at
            // most) are within `data`; `destination` has a chunk and one byte of room (each call below says where), in
            // the core's output, apart from `data`.
            return unsafe scratch.core.encoders.compress(data + (start - pieceStart), count: end - start, into: destination, policy: policy)
        }

        let compressStarted = timings != nil ? MonotonicClock.now : 0
        // A chunk that starts in an earlier piece (the bridge's) goes into `output`: its input isn't all in this piece.
        // It's gathered into the chunk buffer first: the bridged pieces' tails (never overwritten), then this piece's
        // start. The bridge is read here only, before any wait, so each piece's address is used as it's found.
        if chunk < endChunk, chunk * chunkSize < pieceStart {
            let start = chunk * chunkSize
            let end = min(start + chunkSize, size)
            // Unsafe: the chunk buffer's base pointer. Safe: a chunk of storage the core owns, for this block.
            let gathered = unsafe scratch.core.chunk.base
            for part in 0..<job.bridge.count {
                let bridged = job.bridge[part]
                let low = max(start, bridged.fileOffset), high = min(pieceStart, bridged.fileOffset + bridged.count)
                guard low < high else { continue }
                // Unsafe: the bridged piece's address. Safe: its `count` bytes (`pieceBase` checks), which the job holds
                // a reference to until `run` releases it after this returns.
                let base = try unsafe Self.pieceBase(context.source, bridged.contents, count: bridged.count)
                // Unsafe: copies file bytes `low..<high` from the bridged piece into the chunk buffer. Safe: the range
                // is within the piece's (`fileOffset..<fileOffset + count`, by `low` and `high`), whose bytes `base`
                // addresses; in the buffer it's `low - start..<high - start`, within a chunk, since `start <= low` and
                // `high <= pieceStart < start + chunkSize`.
                unsafe (gathered + (low - start)).copyMemory(from: base + (low - bridged.fileOffset), byteCount: high - low)
            }
            // Unsafe: copies the chunk's rest, from this piece's start, into the chunk buffer. Safe: `end - pieceStart`
            // bytes, within the piece (`end <= pieceEnd`); they end at `end - start`, at most a chunk.
            unsafe (gathered + (pieceStart - start)).copyMemory(from: data, byteCount: end - pieceStart)
            // Unsafe: the chunk buffer and the output's start to `compress`. Safe: the chunk's `end - start` bytes
            // gathered above (the bridge's pieces cover `start..<pieceStart`: the planner's rule); `head` is 0, and the
            // output has far more than the chunk and one byte `compress` may write.
            let count = unsafe scratch.core.encoders.compress(gathered, count: end - start, into: out + head, policy: policy)
            record(count)
            head += count
            chunk += 1
        }
        // The rest in place: into the scratch slot after the batch, then moved to `data + inPlace`, while that stays
        // at or before the input not yet read (the next chunk's start).
        var inPlace = 0
        // Unsafe: a pointer 17 chunks (of a chunk and one byte each) into the output. Safe: `outputCapacity` is 18 such
        // chunks and more, so a chunk and one byte of room follow it; it's past the head chunk (the output's first).
        let slot = unsafe out + Decmpfs.batchChunks * (chunkSize + 1) + chunkSize + 1
        while chunk < endChunk {
            // Unsafe: the slot to `compress`. Safe: a chunk and one byte of room (above), apart from the head chunk's
            // bytes and from `data`.
            let count = unsafe compress(chunk, into: slot)
            let consumed = min((chunk + 1) * chunkSize, size) - pieceStart
            guard inPlace + count <= consumed else { break } // Would overwrite unread input: the rest after the turn.
            // Unsafe: copies the chunk's output from the slot over the piece's bytes at `inPlace`. Safe: it ends at
            // `inPlace + count <= consumed`, the end of this chunk's input within the piece (at most `job.count`):
            // bytes already compressed, which no later chunk or bridging job reads; `count` is what `compress` wrote.
            unsafe (data + inPlace).copyMemory(from: slot, byteCount: count)
            record(count)
            inPlace += count
            chunk += 1
        }
        timings?.add(.compress, since: compressStarted)

        let turnStarted = timings != nil ? MonotonicClock.now : 0
        guard let pieceForkStart = await state.waitForTurn(job.piece) else { return } // An earlier piece failed.

        timings?.add(.turn, since: turnStarted)
        // The turn passes on from the lane's job that makes the piece's last writes; until that job is submitted, from
        // here if this throws, the file failed first (the next piece sees that rather than its turn).
        var turnPassed = false
        defer {
            if !turnPassed {
                state.failTurns()
                state.passTurn(forkOffset: nil)
            }
        }
        let lanes = context.lanes
        let descriptor = state.descriptor
        var forkOffset = pieceForkStart
        // Unsafe (both): the output and the piece's bytes, lent to the lanes' jobs. Safe: the core's storage and the
        // piece's held bytes, which this task doesn't touch while it waits for each job.
        let lentOut = unsafe Lent(UnsafeRawPointer(out)), lentData = unsafe Lent(UnsafeRawPointer(data))
        if chunk < endChunk, head + inPlace > 0 {
            // Chunks are left (output caught up with input): the head and in-place bytes first, then the rest a batch at
            // a time.
            // Unsafe (both): the lent bytes in the job's values. Safe: as above.
            try await unsafe lanes.run((state, descriptor, lentOut, lentData, forkOffset, head, inPlace)) { values, _ throws(DiskError) in
                let (state, descriptor, lentOut, lentData, position, headCount, inPlaceCount) = unsafe values
                // Unsafe (both): the head chunk's bytes (the output's start) and the in-place bytes (the piece's start)
                // to `setAttribute`. Safe: written above and not touched since (the batches below start after this job);
                // read during the calls.
                if headCount > 0 {
                    try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentOut.value, count: headCount, position: position, path: state.pathRef)
                }
                if inPlaceCount > 0 {
                    try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentData.value, count: inPlaceCount, position: position + headCount, path: state.pathRef)
                }
            }
            forkOffset += head + inPlace
            head = 0
            inPlace = 0
        }
        // The last batch's bytes are written with the table, in the job that passes the turn on.
        var batch = 0
        while chunk < endChunk {
            if batch > 0 {
                // Unsafe (both): the lent output in the job's values. Safe: as above.
                try await unsafe lanes.run((state, descriptor, lentOut, forkOffset, batch)) { values, _ throws(DiskError) in
                    let (state, descriptor, lentOut, position, count) = unsafe values
                    // Unsafe: the output's base to `setAttribute`. Safe: the batch's `count` bytes just written there,
                    // in the core's storage, which only this job reads while the writer waits.
                    try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentOut.value, count: count, position: position, path: state.pathRef)
                }
                forkOffset += batch
                batch = 0
            }
            let batchEnd = min(endChunk, chunk + Decmpfs.batchChunks)
            let started = timings != nil ? MonotonicClock.now : 0
            while chunk < batchEnd {
                // Unsafe: the output at `batch` to `compress`. Safe: a batch is at most 16 chunks, so `batch` is at
                // most 15 chunks of a chunk and one byte, leaving that much room within the output (the head chunk's
                // bytes there are already written to the fork). These chunks' input wasn't overwritten in place: the
                // moves stopped before the first of them.
                let count = unsafe compress(chunk, into: out + batch)
                record(count)
                batch += count
                chunk += 1
            }
            timings?.add(.compress, since: started)
        }
        // What's left to write: the head and in-place bytes (no chunks were left), or the last batch.
        let written = forkOffset + head + inPlace + batch
        // The table entries for this piece's chunks: sizes to offsets (the Resource Manager's from 0x104, beside the
        // sizes), plus the Apple codecs' end for the last piece.
        var offset = pieceForkStart
        let offsetBase = layout == .offsets ? 0 : ForkLayout.blockTable
        for index in 0..<sizes {
            // Unsafe (the next two): loads entry `index`'s size and stores its offset in its first word. Safe: `index <
            // sizes`, entries `record` stored, within the table; its storage is aligned to 16 bytes (`RawStorage.small`)
            // and entries are 4 or 8 bytes apart, so the load is aligned.
            let count = Int(UInt32(littleEndian: unsafe table.load(fromByteOffset: index * entrySize + sizeOffset, as: UInt32.self)))
            unsafe table.storeBytes(of: UInt32(offset - offsetBase).littleEndian, toByteOffset: index * entrySize, as: UInt32.self)
            offset += count
        }
        var entries = sizes
        if pieceEnd == size, layout == .offsets {
            // Unsafe: stores the fork's end after the piece's entries. Safe: entry `sizes`, at most `endChunk -
            // firstChunk`, the last of the `endChunk - firstChunk + 1` reserved.
            unsafe table.storeBytes(of: UInt32(written).littleEndian, toByteOffset: entries * 4, as: UInt32.self)
            entries += 1
        }
        // Unsafe: the table lent to the job. Safe: the core's storage, its first `entries` entries stored above; this
        // task doesn't touch it while it waits.
        let lentTable = unsafe Lent(UnsafeRawPointer(table))
        // Where the piece's first entry goes in the fork's table.
        let tablePosition = layout == .offsets ? firstChunk * 4 : ForkLayout.blockTable + 4 + firstChunk * 8
        // The counts in one value (the job's values are copied into its node, ``LaneJob/valueCapacity`` bytes).
        let counts = PieceWrites(
            position: forkOffset, head: head, inPlace: inPlace, batch: batch, table: entries * entrySize, tablePosition: tablePosition, written: written
        )
        turnPassed = true
        // Unsafe (both): the lent bytes in the job's values. Safe: as above.
        try await unsafe lanes.run((state, descriptor, lentOut, lentData, lentTable, counts)) { values, _ throws(DiskError) in
            let (state, descriptor, lentOut, lentData, lentTable, counts) = unsafe values
            let position = counts.position, headCount = counts.head, inPlaceCount = counts.inPlace, batchCount = counts.batch
            let tableCount = counts.table, tablePosition = counts.tablePosition, written = counts.written
            var ended = false
            // The next piece goes on as soon as this one's writes are done; a failure fails the file first, so the next
            // piece sees that rather than its turn.
            defer {
                if !ended { state.failTurns() }
                state.passTurn(forkOffset: ended ? written : nil)
            }
            // Unsafe (each call): bytes lent above to `setAttribute`: the head chunk's (the output's start), the
            // in-place ones (the piece's start), the last batch (the output's start: no head then), the table. Safe:
            // each count is what was written there, and nothing changes them while the writer waits; read during the
            // calls.
            if headCount > 0 {
                try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentOut.value, count: headCount, position: position, path: state.pathRef)
            }
            if inPlaceCount > 0 {
                try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentData.value, count: inPlaceCount, position: position + headCount, path: state.pathRef)
            }
            if batchCount > 0 {
                try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentOut.value, count: batchCount, position: position, path: state.pathRef)
            }
            if tableCount > 0 {
                try unsafe WriterCore.setAttribute(descriptor, Decmpfs.resourceFork, lentTable.value, count: tableCount, position: tablePosition, path: state.pathRef)
            }
            ended = true
        }
    }

    private nonisolated(nonsending) mutating func pieceDone(_ index: Int) async {
        let state = context.largeFiles[index]
        if state.outstanding.subtract(1, ordering: .acquiringAndReleasing).newValue == 0 {
            await finishLargeFile(index)
        }
    }

    /// The last piece is written (or the file failed): finish it on a lane (a fork that didn't pay is rewritten plain,
    /// its decompression here, outside the lanes), close it, and free its slot.
    private nonisolated(nonsending) mutating func finishLargeFile(_ index: Int) async {
        let state = context.largeFiles[index]
        let started = timings != nil ? MonotonicClock.now : 0
        let (failed, forkOffset) = state.progress
        var ok = !failed && !context.isStopped
        if ok {
            let scratch = ownScratch()
            // The large file's path, for messages from the shared steps.
            // Unsafe: the slot's path storage, as a pointer, to `setPath`. Safe: the `pathCount` bytes the planner
            // copied there (an entry's path, under `PATH_MAX`, as `setPath` needs), in storage the slot owns, which
            // lives as long as the extraction; `setPath` copies them.
            unsafe scratch.core.setPath(unsafe UnsafeRawPointer(state.path.base), count: state.pathCount)
            let descriptor = state.descriptor, size = state.size, policy = state.policy
            do throws(DiskError) {
                // The fork's header (the pieces wrote the table) and the file's attributes, in one job; unless the fork
                // doesn't pay: then the header isn't written, the file is rewritten plain, and finished after. (The
                // slot's fields were set by the planner before its first piece was queued.)
                let compressed = try await context.lanes.run((scratch, state, forkOffset)) { values, _ throws(DiskError) -> Bool? in
                    let (scratch, state, forkOffset) = values
                    var compressed = false
                    if let policy = state.policy {
                        compressed = try scratch.core.finishStreamedFork(state.descriptor, end: forkOffset, size: state.size, policy: policy, writesTable: false)
                        if !compressed { return nil }
                    }
                    _ = try scratch.core.finish(
                        state.descriptor, metadata: state.metadata, mode: state.mode, compressed: compressed, deferred: state.deferred, attributes: .none
                    )
                    return compressed
                }
                if compressed == nil, let policy {
                    try await context.lanes.unpack(descriptor, size: size, codec: policy.codec, scratch: scratch, timings: timings)
                    try await context.lanes.run((scratch, state)) { values, _ throws(DiskError) in
                        let (scratch, state) = values
                        _ = try scratch.core.finish(
                            state.descriptor, metadata: state.metadata, mode: state.mode, compressed: false, deferred: state.deferred, attributes: .none
                        )
                    }
                }
                context.counters.count(compressed == true ? .resourceFork : .plain, bytes: size)
                // A fork that pays ends where the pieces' chunks did, plus zlib's map; one that didn't was unpacked.
                let stored = if compressed == true, let policy { StoredSize.fork(policy.codec.forkLayout.forkCount(end: forkOffset), policy.codec) } else { StoredSize.plain(size) }
                slot?.addFile(bytes: 0, size: size, stored: stored)
            } catch {
                ok = false
                context.fail(.disk(error), path: state.pathRef.string, tag: state.tag)
            }
        }
        let made = ok
        // Closed, and a half-written file removed. The job doesn't throw.
        _ = try? await context.lanes.run((state, made)) { values, _ throws(DiskError) in
            let (state, made) = values
            state.file.close()
            if !made {
                // Unsafe: a C string from `leaf` bytes into the slot's path storage, to `unlinkat`. Safe: the planner
                // copied the path there NUL-terminated, with `leaf` where its last component starts; the slot owns the
                // storage, and the planner doesn't reuse the slot until its index is released, below.
                _ = unsafe Sys.unlinkat(state.directory, state.path.base.advanced(by: state.leaf).assumingMemoryBound(to: CChar.self), AT_SYMLINK_NOFOLLOW_ANY)
            }
        }
        // A later entry at the same item, waiting for this file, goes on.
        if state.sequence >= 0 { context.jobStates?.finish(state.sequence, made: ok) }
        timings?.add(.largeFileFinish, since: started)
        // A sparse file's map can be large: not kept for the slot's next file.
        state.map.removeAll()
        context.freeLargeFiles.release(index)
    }
}

/// (Not the writer's: a lane's job body captures nothing, and naming the writer would capture its source's metadata, a malloc a
/// job.)
// A sparse file on APFS, which keeps a hole under 16 MiB only if it's punched once the bytes behind it are written.
//
// A small hole costs least as zeros in one large write with the pieces around it, punched well after: a write of its own allocates space for
// each piece (15 us, for 4 KiB), and punching a file just written as one stretch takes a third of the time of punching between
// writes (measured 2026-12-22, Disk/RESULTS.md: 5,000 pieces of 4 KiB in 50 ms, against 130 with a write and a punch in turn).
extension LargeFile {
    /// The space free on the volume from which small holes are written as zeros: far more than every open file's zeros take at once
    /// (each up to twice ``punchLag``), so they never make another file's write find the disk full.
    static var fillingFreeByteCount: Int { 4 << 30 }
}

private extension LargeFile {
    /// The largest hole written as zeros: above it, writing them takes longer than the write saved.
    static var largestFilledHole: Int { 128 << 10 }
    /// How far the punches stay behind the writes, and how much is let past that before the next ones: what a file's zeros take on the
    /// disk meanwhile is twice this, and a stretch.
    static var punchLag: Int { 16 << 20 }
    /// What one lane job writes, about (a hole's zeros more at most), and the most holes one punches: between two jobs, a stopped
    /// extraction stops.
    static var jobByteCount: Int { 4 << 20 }
    static var punchesPerJob: Int { 1_024 }
    /// The most calls one job writes in: pieces alone, or stretches between large holes.
    static var writesPerJob: Int { 64 }
    /// What the kernel flushes at once (4 KiB on Intel, where this is only more than enough): a page written after a hole in it is punched
    /// fills the hole again.
    static var pageSize: Int { 16 << 10 }

    /// Writes some of a sparse file's next `count` stored bytes, at `data`: in stretches, each the pieces up to a large hole with the small
    /// ones between them as zeros, or a piece at a time where holes aren't filled. In the turn of the piece they're of.
    ///
    /// The size is set first on APFS, not by the writes: growing a file writes the page it ended in.
    ///
    /// - Returns: The stored bytes written.
    @unsafe
    func writeRuns(_ data: UnsafeRawPointer, count: Int, slots: VolumeSlots?) throws(DiskError) -> Int {
        if needsSize, holeBlockSize > 0 { try setSize() }
        if fillsHoles {
            // Unsafe: the caller's bytes. Safe: `count` of them, as here.
            let (done, failed) = unsafe writeStretches(data, count: count, slots: slots)
            guard failed else { return done }
            // The disk is full, or something else is wrong: what the call wrote goes, with every zero before it, and the pieces alone
            // say what (or fit). From here on the file's holes aren't filled.
            fillsHoles = false
            Sys.punchHole(descriptor, writtenEnd..<map.size, blockSize: holeBlockSize)
            while punchHoles(through: writtenEnd & ~(Self.pageSize - 1), limit: Self.punchesPerJob) {}
            if done > 0 { return done }
        }
        var done = 0, writes = 0
        while done < count, writes < Self.writesPerJob {
            let run = cursor.next(count - done, in: map)
            // Unsafe: an address in the caller's bytes, to `writeMeasured`. Safe: `done` is under `count`, and the run is no
            // longer than what's left.
            try unsafe FileIO.writeMeasured(descriptor, data + done, count: run.count, at: run.offset, path: pathRef, slots: slots)
            done += run.count
            writtenEnd = run.offset + run.count
            writes += 1
        }
        return done
    }

    /// Writes stretches, each in one call with its holes as zeros, up to a job's: the stored bytes written, and whether a call failed or
    /// fell short (the caller writes what it had again, to the same places).
    @unsafe
    private func writeStretches(_ data: UnsafeRawPointer, count: Int, slots: VolumeSlots?) -> (done: Int, failed: Bool) {
        // Unsafe: a null buffer, to fill the array with. Safe: never passed on: only the first `used` are, each set below.
        var buffers = unsafe InlineArray<1_024, iovec>(repeating: iovec(iov_base: nil, iov_len: 0))
        let zeros = InlineArray<16_384, UInt8>(repeating: 0)
        // Locals: read and moved on once a piece, and a file may have a hundred thousand.
        let map = map
        var cursor = cursor, taken = 0, done = 0, written = 0, writes = 0
        // Unsafe: the zeros' address, and those of the caller's bytes, in the buffers of calls made here. Safe: `zeros` outlives the
        // calls, which only read (`iovec` has no pointer to constant bytes).
        return zeros.span.withUnsafeBytes { zeros in
            let zero = unsafe UnsafeMutableRawPointer(mutating: zeros.baseAddress!)
            while done < count, written < Self.jobByteCount, writes < Self.writesPerJob {
                var used = 0, length = 0, start = 0
                while taken < count, written + length < Self.jobByteCount {
                    var next = cursor
                    let run = next.next(min(count - taken, Self.jobByteCount - written - length), in: map)
                    // The hole before a stretch is filled as those in it: a small one left out makes every punch after it slower.
                    if run.hole.count <= Self.largestFilledHole {
                        // Room for the hole's zeros and the piece.
                        guard unsafe used + run.hole.count / zeros.count + 2 <= buffers.count else { break }
                        if used == 0 { start = run.hole.isEmpty ? run.offset : run.hole.lowerBound }
                        var left = run.hole.count
                        while left > 0 {
                            let part = min(left, zeros.count)
                            unsafe buffers[used] = unsafe iovec(iov_base: zero, iov_len: part)
                            used += 1
                            left -= part
                        }
                        length += run.hole.count
                    } else if used == 0 {
                        start = run.offset
                    } else {
                        break
                    }
                    unsafe buffers[used] = unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: data + taken), iov_len: run.count)
                    used += 1
                    length += run.count
                    taken += run.count
                    cursor = next
                }
                let measured = length >= WriteRateMeter.smallestWrite ? slots : nil
                measured?.writeRate.withLock { $0.begin(at: MonotonicClock.now) }
                // Unsafe: the buffers to `pwritev`. Safe: `used` set above, valid for the call.
                let result = unsafe buffers.span.withUnsafeBufferPointer { unsafe Sys.pwritev(descriptor, $0.baseAddress!, used, start) }
                measured?.writeRate.withLock { $0.end(max(0, result), at: MonotonicClock.now) }
                guard result == length else { return (done, true) }
                self.cursor = cursor
                writtenEnd = start + length
                done = taken
                written += length
                writes += 1
            }
            return (done, false)
        }
    }

    /// Where the next punches go up to, once the writes are far enough past the first hole left (one at least ends before): `nil` before.
    var punchEnd: Int? {
        guard holeBlockSize > 0, nextHole < map.holeCount else { return nil }
        let first = map.hole(nextHole).upperBound
        if fillsHoles { return writtenEnd - first > 2 * Self.punchLag ? writtenEnd - Self.punchLag : nil }
        // Without zeros in the way there's nothing to wait for but the page the next piece may start in.
        let end = writtenEnd & ~(Self.pageSize - 1)
        return first <= end ? end : nil
    }

    /// Punches the next holes that end by `end`, at most `limit`: whether there are more.
    func punchHoles(through end: Int, limit: Int) -> Bool {
        var left = limit
        while nextHole < map.holeCount {
            let hole = map.hole(nextHole)
            guard hole.upperBound <= end else { return false }
            guard left > 0 else { return true }
            // The last one to the end of its block, which the file ends in: a hole's too.
            let isLast = nextHole == map.holeCount - 1
            let upperBound = isLast ? hole.upperBound.addingSaturating(max(holeBlockSize, 1) - 1) : hole.upperBound
            if !hole.isEmpty { Sys.punchHole(descriptor, hole.lowerBound..<upperBound, blockSize: holeBlockSize) }
            nextHole += 1
            left -= 1
        }
        return false
    }

    /// Whether the file, every byte of it written, has its size to set or holes to punch.
    var needsEnd: Bool { needsSize || holeBlockSize > 0 && nextHole < map.holeCount }

    /// Ends a file whose bytes are all written: its size, if they don't make it, and the holes left, some of them: whether there are more.
    func endSparse() throws(DiskError) -> Bool {
        if needsSize { try setSize() }
        guard holeBlockSize > 0 else { return false }
        return punchHoles(through: map.size, limit: Self.punchesPerJob)
    }

    /// (Elsewhere than on APFS the size is set last: a volume without holes writes zeros to reach it, and would write them where the
    /// pieces go too.)
    private func setSize() throws(DiskError) {
        guard Sys.ftruncate(descriptor, map.size) == 0 else { throw .system("ftruncate", path: pathRef.string, code: errno) }
        needsSize = false
    }
}

extension ExtractionContext {
    /// Waits for job `sequence`: an earlier file a later entry replaces (``DuplicatePolicy/keepLast``), on the planner or
    /// a writer, never on a lane. A file a writer holds prepared while its source writes is taken from its offer
    /// (``PreparedOffers``) and made here, on a lane: that source may be waiting for this very waiter.
    nonisolated(nonsending) func waitForJob(_ sequence: Int) async -> JobStates.Outcome {
        guard let jobStates else { return .made }
        while true {
            var taken: PreparedBatch?
            let outcome = await jobStates.wait(sequence) { sequence in
                taken = offers?.take(holding: sequence)
                return taken != nil
            }
            if let outcome { return outcome }
            guard let batch = taken else { continue }
            // The job never throws: each file's failure is recorded as it happens. Then the wait finds the job done.
            _ = try? await lanes.run((self as any PreparedMaking, batch)) { values, core throws(DiskError) in
                values.0.make(values.1, core: &core)
            }
        }
    }
}

/// What makes a batch of prepared files on a lane: the extraction's context, without its source's type (a lane's job
/// body captures nothing, and naming `Source` would capture its metadata).
protocol PreparedMaking: AnyObject, Sendable {
    func make(_ batch: PreparedBatch, core: inout WriterCore)
}

extension ExtractionContext: PreparedMaking {
    func make(_ batch: PreparedBatch, core: inout WriterCore) {
        Writer<Source>.make(batch, context: self, core: &core)
    }
}
