import Bytes
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Small whole files a writer has compressed and not made yet: it makes them together, in one file system lane's job
/// (`Writer.makePrepared()`), instead of handing a lane one job per file.
///
/// In an Xcode extraction (125,000 files of 1 MiB or less) a job per file cost a hand-off each way per file (the
/// writer's wait, then its resumption on a pool shared with the source's decoders); made 16 at a time, a sixteenth of
/// them.
///
/// Each file's stored form (its compressed attribute or fork, or its bytes, plain) and its path are copied into one
/// arena, so the source's bytes are released at once and nothing the file needs is shared: the core's output and path
/// buffers are the next file's. The arena is made on first use and kept, as the core's other buffers.
///
/// A prepared file holds back what waits for it: its ``JobStates`` entry (a later file at the same item) is finished
/// once it's made. So a writer makes its prepared files before anything that may wait (a job that isn't a small whole
/// file, an empty queue): the waits never depend on files a waiting writer holds.
struct PreparedFiles: ~Copyable {
    /// How a prepared file is stored.
    enum Form {
        case plain
        /// The `decmpfs` attribute, header and data, of this codec.
        case inline(DiskCodec)
        /// The resource fork (table and chunks), then a `decmpfs` header of this codec's type.
        case fork(DiskCodec)
    }

    struct Item {
        var directory: Int32
        /// Where the file's name starts in its path.
        var leaf: Int
        /// The path's offset in the arena (NUL-terminated).
        var path: Int
        /// The stored bytes' offset in the arena, and their count.
        var bytes: Int
        var byteCount: Int
        /// The file's size.
        var size: Int
        var form: Form
        var finalMode: mode_t
        var metadata: EntryMetadata
        var deferred: Bool
        /// Its extended attributes, in the context's ``AttributeBlobs`` (not copied: they stay).
        var attributes: AttributeBlob
        var identity: Int
        /// The job's ``JobStates`` sequence (-1: none), its `order`, and its tag, set by the writer once the file is prepared.
        var sequence = -1
        var order = 0
        var tag = 0
        /// How it ended up, once made (`nil`: not made: failed, or skipped after a stop).
        var stored: StoredForm?

        /// What it takes as stored, once made: its bytes, its attribute's, or its fork's and the attribute's header.
        @inline(__always)
        var storedSize: StoredSize {
            switch form {
            case .plain: .plain(size)
            case let .inline(codec): .inline(byteCount, codec)
            case let .fork(codec): .fork(byteCount, codec)
            }
        }
    }

    /// Files prepared at most before they're made (``ExtractionSettings/preparedFiles``).
    let fileLimit: Int
    /// Arena bytes in use from which the files are made at once (``ExtractionSettings/preparedBytes``).
    let byteLimit: Int
    /// Arena bytes a file of `size` bytes may need: its stored form (its bytes, or an inline attribute of up to
    /// ``Decmpfs/maximumInlineAttribute`` bytes, or a fork smaller than the file) and its path.
    static func need(size: Int) -> Int { max(size, Decmpfs.maximumInlineAttribute) + Int(PATH_MAX) + 1 }

    private(set) var items: [Item] = []
    private var storage: RawStorage?
    private(set) var used = 0
    /// The arena's size: room for the largest file prepared (`largestFile`) and the byte limit.
    let capacity: Int

    /// Files of up to `largestFile` bytes are prepared, `fileLimit` and `byteLimit` bytes at most before they're made.
    init(largestFile: Int, fileLimit: Int, byteLimit: Int) {
        self.fileLimit = max(1, fileLimit)
        self.byteLimit = max(0, byteLimit)
        capacity = Self.need(size: largestFile) + self.byteLimit
    }

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    /// Whether a file of `size` bytes fits in what's left of the arena.
    func fits(size: Int) -> Bool { used + Self.need(size: size) <= capacity }

    /// Whether the files should be made now.
    var isFull: Bool { items.count >= fileLimit || used >= byteLimit }

    /// The arena's base, made on first use.
    mutating func base() -> UnsafeMutableRawPointer {
        if let storage { return unsafe storage.base }
        let made = RawStorage(byteCount: capacity)
        storage = made
        return unsafe made.base
    }

    /// The arena's base, once made (a file is prepared).
    var arena: UnsafeMutableRawPointer {
        // Unsafe: the storage's base pointer. Safe: `prepareFile` made the storage before any item exists, and it lives
        // as long as these files.
        unsafe storage!.base
    }

    /// The path of file `index`, for a failure's message.
    func path(_ index: Int) -> String {
        // Unsafe: the arena's path as a C string. Safe: `prepareFile` copied it there NUL-terminated, and the arena
        // lives as long as these files.
        unsafe PathRef(cString: (arena + items[index].path).assumingMemoryBound(to: CChar.self)).string
    }

    /// Reserves `count` bytes of the arena and returns their offset. The caller checked `fits` for the file.
    mutating func reserve(_ count: Int) -> Int {
        precondition(used + count <= capacity, "a prepared file past the arena")
        let offset = used
        used += count
        return offset
    }

    mutating func append(_ item: Item) {
        if items.capacity == 0 { items.reserveCapacity(fileLimit) }
        items.append(item)
    }

    /// Forgets the last file prepared (its source failed after its last write): it's never made.
    mutating func removeLast() {
        let item = items.removeLast()
        used = item.path
    }

    mutating func setLast(sequence: Int, order: Int, tag: Int) {
        items[items.count - 1].sequence = sequence
        items[items.count - 1].order = order
        items[items.count - 1].tag = tag
    }

    mutating func setStored(_ index: Int, _ stored: StoredForm?) {
        items[index].stored = stored
    }

    /// Forgets every file (made, or not).
    mutating func removeAll() {
        items.removeAll(keepingCapacity: true)
        used = 0
    }
}

extension WriterCore {
    /// Keeps a whole file `prepare` made `form` of (its path in the path buffer, `pathCount` bytes) to be made later,
    /// copying what it needs into the prepared files' arena. `data` is the file's `count` bytes (or `nil`), read for a
    /// plain file only, during the call. The caller checked the arena has room (`PreparedFiles.fits`).
    mutating func prepareFile(
        _ form: Form, data: UnsafeRawPointer?, count: Int, directory: Int32, leaf: Int, pathCount: Int, metadata: EntryMetadata,
        finalMode: mode_t, deferred: Bool, attributes: AttributeBlob, identity: Int
    ) {
        let stored: PreparedFiles.Form
        let byteCount: Int
        switch form {
        case .plain:
            stored = .plain
            byteCount = count
        case let .inline(attributeCount, codec):
            stored = .inline(codec)
            byteCount = attributeCount
        case let .fork(forkCount, codec):
            stored = .fork(codec)
            byteCount = forkCount
        case .batches:
            preconditionFailure("only files of one batch are prepared")
        }
        // Unsafe: the arena's base pointer, kept for this call. Safe: `capacity` bytes the prepared files own, which
        // live as long as the core; every use below is within what `reserve` hands out.
        let base = unsafe prepared.base()
        let pathOffset = prepared.reserve(pathCount + 1)
        // Unsafe: copies the path and its NUL into the arena. Safe: the path buffer holds `pathCount` bytes and a NUL
        // (`pop`, or `setPath`), under `PATH_MAX`; the `pathCount + 1` bytes reserved at `pathOffset` are within the
        // arena (`reserve` checks), a separate allocation.
        unsafe (base + pathOffset).copyMemory(from: path, byteCount: pathCount + 1)
        let bytesOffset = prepared.reserve(byteCount)
        if byteCount > 0 {
            switch stored {
            case .plain:
                // Unsafe: copies the file's bytes into the arena. Safe: `data` is `count` readable bytes (the caller's
                // contract; not `nil`, as `count > 0`), and `count` bytes were reserved at `bytesOffset`.
                if let data = unsafe data { unsafe (base + bytesOffset).copyMemory(from: data, byteCount: count) }
            case .inline, .fork:
                // Unsafe: copies the attribute or fork `prepare` wrote at the output's start into the arena. Safe:
                // `byteCount` bytes there (the form's count), in the core's output, a separate allocation; as many were
                // reserved at `bytesOffset`.
                unsafe (base + bytesOffset).copyMemory(from: output.base, byteCount: byteCount)
            }
        }
        prepared.append(PreparedFiles.Item(
            directory: directory, leaf: leaf, path: pathOffset, bytes: bytesOffset, byteCount: byteCount, size: count, form: stored,
            finalMode: finalMode, metadata: metadata, deferred: deferred, attributes: attributes, identity: identity
        ))
    }

    /// Makes prepared file `index` of `files` (any writer's: this core's path buffer isn't used): creates it, writes its
    /// stored form, sets its attributes, closes it. A file system lane's work.
    ///
    /// - Parameter failure: Set to what kept its extended attributes from being set: the file is made all the same
    ///   (``finish(_:metadata:mode:compressed:deferred:attributes:)``).
    /// - Returns: How it's stored (``StoredForm/skipped`` if something was there and the policy is
    ///   ``ExistingItemPolicy/skip``).
    mutating func makePrepared(
        _ files: borrowing PreparedFiles, _ index: Int, identities: FileIdentities?, failure: inout DiskError?
    ) throws(DiskError) -> StoredForm {
        let item = files.items[index]
        // Unsafe: the arena's base pointer, kept for this call. Safe: as in `prepareFile`; only the item's path and
        // bytes, which `prepareFile` copied there, are read through it.
        let base = unsafe files.arena
        // The core names files from its path buffer: the file's own path in the arena while it's made, then the writer's
        // buffer again.
        let own = unsafe path
        // Unsafe: points the path at the arena's copy. Safe: `prepareFile` copied the path and its NUL there, and the
        // arena outlives this call; `path` is restored before this returns (the `defer`).
        unsafe path = base + item.path
        defer { unsafe path = own }
        let descriptor = try create(directory: item.directory, leaf: item.leaf, mode: item.finalMode)
        guard descriptor >= 0 else { return .skipped }
        if item.identity >= 0, let identities {
            var info = stat()
            if Sys.fstat(descriptor, &info) == 0 { identities.record(item.identity, info) }
        }
        do throws(DiskError) {
            // Unsafe: the stored bytes' address. Safe: `byteCount` bytes `prepareFile` copied there, in the arena.
            let bytes = unsafe UnsafeRawPointer(base + item.bytes)
            let compressed: Bool
            let stored: StoredForm
            switch item.form {
            case .plain:
                // Unsafe: the file's bytes to `writeFully`. Safe: as above, read during the call.
                if item.byteCount > 0 { try unsafe FileIO.writeFully(descriptor, bytes, count: item.byteCount, at: 0, path: pathRef) }
                compressed = false
                stored = .plain
            case .inline:
                // Unsafe: the attribute's bytes to `setAttribute`. Safe: as above, read during the call.
                try unsafe setAttribute(descriptor, Decmpfs.attribute, bytes, count: item.byteCount, position: 0)
                compressed = true
                stored = .inline
            case let .fork(codec):
                // Unsafe: the fork's bytes to `setAttribute`. Safe: as above, read during the call.
                try unsafe setAttribute(descriptor, Decmpfs.resourceFork, bytes, count: item.byteCount, position: 0)
                try setHeader(descriptor, type: codec.types.fork, size: item.size)
                compressed = true
                stored = .resourceFork
            }
            failure = try finish(
                descriptor, metadata: item.metadata, mode: item.finalMode, compressed: compressed, deferred: item.deferred, attributes: item.attributes
            )
            Sys.close(descriptor)
            return stored
        } catch {
            abandon(descriptor, directory: item.directory, leaf: item.leaf)
            throw error
        }
    }
}

/// A writer's prepared files on their way to a file system lane: the writer moves its core's files in, a lane makes
/// them and empties it, and the writer waits for that before it moves the next ones in. Or a wait for one of them takes
/// the batch from the writer's ``PreparedOffer`` and makes it (``ExtractionContext/waitForJob(_:)``); the writer then
/// starts a new one.
final class PreparedBatch: @unchecked Sendable {
    // Unchecked: used by one thread at a time, handed over through a lane's queue and a continuation, or an offer's lock
    // (each a barrier).
    var files: PreparedFiles
    /// The writer's progress slot, which counts the files as they're made (whoever makes them).
    let slot: ExtractionProgress.Slot?

    init(_ files: consuming PreparedFiles, slot: ExtractionProgress.Slot?) {
        self.files = files
        self.slot = slot
    }
}

/// Where writers' prepared files wait while their sources write the next prepared file (``DuplicatePolicy/keepLast``
/// only): a source's write may wait for anything (the planner, a decoder), and the planner or another writer may be
/// waiting for one of those files. Whoever waits takes the batch and makes it; the writer takes it back before it
/// prepares the next file (``FileOutput``), or finds it gone and starts a new batch.
///
/// A waiter sets its job's waited bit, then looks at the offers (``JobStates/wait(_:unless:)``); a writer offers a
/// batch only if none of its files has the bit set, under the same lock: one of the two sees the other. A batch that's
/// waited for isn't offered but made at once.
final class PreparedOffers: Sendable {
    /// Each writer's offered batch, or `nil`.
    private let held: Mutex<[PreparedBatch?]>

    init(writers: Int) {
        held = Mutex(Array(repeating: nil, count: writers))
    }

    /// Writer `writer` offers `batch`: `false` (nothing offered) if one of its files is waited for (`isWaited`).
    func offer(_ batch: PreparedBatch, writer: Int, isWaited: (Int) -> Bool) -> Bool {
        held.withLock { held in
            for item in batch.files.items where item.sequence >= 0 && isWaited(item.sequence) {
                return false
            }
            held[writer] = batch
            return true
        }
    }

    /// Writer `writer` takes its batch back: `nil` if a wait took it.
    func takeBack(writer: Int) -> PreparedBatch? {
        held.withLock { $0[writer].take() }
    }

    /// A wait for job `sequence` takes the batch that holds it, to make it: `nil` if none is offered.
    func take(holding sequence: Int) -> PreparedBatch? {
        held.withLock { held in
            for writer in held.indices {
                guard let batch = held[writer], batch.files.items.contains(where: { $0.sequence == sequence }) else { continue }
                held[writer] = nil
                return batch
            }
            return nil
        }
    }
}
