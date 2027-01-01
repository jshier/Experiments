import Bytes
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A small whole file that's compressed and not made yet: a record in its writer's ``PreparedBlock``, made by a file
/// system lane while the writer goes on with the next job.
///
/// Extracting many small files, the file system is the limit, and the CPU work of the large ones comes later: a writer
/// that waited for each batch it prepared left three quarters of an M3 Ultra's cores idle for the first two thirds of
/// Xcode's extraction, and the lanes idle for the rest. Now the cores run ahead and finished files wait, in the form
/// they're stored in, for as many bytes as ``ExtractionSettings/waitingBytes`` allows.
///
/// A record has all the file needs: its stored form (its compressed attribute or fork, or its bytes, plain) and its
/// path, both copied into the block, so the source's bytes are released at once.
struct PreparedFile {
    /// How a prepared file is stored.
    enum Form {
        case plain
        /// The `decmpfs` attribute, header and data, of this codec.
        case inline(DiskCodec)
        /// The resource fork (table and chunks), then a `decmpfs` header of this codec's type.
        case fork(DiskCodec)
        /// Not a file: a folder the planner made, to get the destination's quarantine (``markingFolder(at:count:claim:)``).
        case folderQuarantine
    }

    var directory: Int32
    /// Where the file's name starts in its path.
    var leaf: Int
    /// The path's offset in the block (NUL-terminated).
    var path: Int
    /// The stored bytes' offset in the block, and their count.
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
    /// The job's ``JobStates`` sequence (-1: none), its `order`, and its tag.
    var sequence = -1
    var order = 0
    var tag = 0
    /// The writer that prepared it: whose progress slot counts it once it's made.
    var writer: Int
    /// Where the record after it starts in the block.
    var end: Int

    /// What it takes as stored, once made: its bytes, its attribute's, or its fork's and the attribute's header.
    @inline(__always)
    var storedSize: StoredSize {
        switch form {
        case .plain, .folderQuarantine: .plain(size)
        case let .inline(codec): .inline(byteCount, codec)
        case let .fork(codec): .fork(byteCount, codec)
        }
    }

    /// A record that gives the folder at a full path of `count` bytes the quarantine; its `order` is the folder's claim.
    static func markingFolder(at path: Int, count: Int, claim: Int) -> PreparedFile {
        PreparedFile(
            directory: -1, leaf: 0, path: path, bytes: 0, byteCount: 0, size: 0, form: .folderQuarantine, finalMode: 0, metadata: EntryMetadata(), deferred: false,
            attributes: .none, identity: -1, order: claim, writer: 0, end: path - MemoryLayout<PreparedFile>.size + need(pathCount: count, byteCount: 0)
        )
    }

    /// Bytes a record takes with a path of `pathCount` bytes and `byteCount` stored: itself, the path and its NUL, and
    /// the bytes, to the next place a record can start.
    static func need(pathCount: Int, byteCount: Int) -> Int {
        (MemoryLayout<PreparedFile>.size + pathCount + 1 + byteCount + 15) & ~15
    }
}

/// Memory for prepared files, filled by one writer from its start and emptied by the lanes, a record after another.
///
/// The writer that has it open appends records and publishes each (``FileSystemLanes/publish(_:at:)``) once its source
/// is done with the file. It starts again at the beginning when every record is made (``isIdle``), and gives the block up
/// when the next one doesn't fit; the last record made then puts it on the lanes' free list.
///
/// A block is a place in a ``PreparedSlab``, which the lanes own and free when every record is made: no allocation of its own.
@safe
struct PreparedBlock: @unchecked Sendable {
    // Unchecked: bytes past the records published are the writer's alone (`isOpen`); a record published is read by the
    // one lane that took it, and its bytes are written again only after `unfinished` is 0 (stored with release
    // ordering after the lane's last read, loaded with acquire ordering by the writer) or after the lanes' lock gave the
    // block to another writer. `ready`, `takeOffset`, `isOpen`, and `next` are reached only under the lanes' lock.

    /// A block's size: the largest record (a file of 1 MiB, stored plain, and its path), in whole pages. Small, since a writer that's ahead
    /// of the lanes fills its block to the end before it gets another: twice as large, an SDK took 40 MB more.
    static var byteCount: Int { 1 << 20 + RawStorage.pageSize }

    /// What's known of a block, at its slab's start.
    @safe
    struct Header: ~Copyable {
        let unfinished = Atomic<Int>(0)
        var ready = 0
        var takeOffset = 0
        var isOpen = true
        var next: PreparedBlock?
        let base: UnsafeMutableRawPointer
        #if DEBUG
        var faults: SyscallFaults?
        var scope: DescriptorAudit.Scope?
        #endif

        init(base: UnsafeMutableRawPointer) { unsafe self.base = base }
    }

    // Unsafe (throughout): what's at this address. Safe: an initialized header of a slab, which outlives every use of its blocks: the lanes free
    // slabs when the writers are done and every record is made (`FileSystemLanes.finishFiles`), or with themselves.
    private let header: UnsafeMutablePointer<Header>

    init(header: UnsafeMutablePointer<Header>) { unsafe self.header = header }

    /// Records published and not made yet: changed under the lanes' lock.
    var unfinished: Int { unsafe header.pointee.unfinished.load(ordering: .relaxed) }
    /// One more record is published (under the lanes' lock).
    func addUnfinished() { unsafe header.pointee.unfinished.store(unfinished + 1, ordering: .relaxed) }
    /// `count` records are made, or dropped (under the lanes' lock): how many are left. Release ordering: everything the lane read of them is
    /// read before the writer, which loads it with acquire ordering (``isIdle``), writes there again.
    func finish(_ count: Int) -> Int {
        let left = unfinished - count
        unsafe header.pointee.unfinished.store(left, ordering: .releasing)
        return left
    }

    /// Records published that no lane has taken, and the offset of the first.
    var ready: Int {
        get { unsafe header.pointee.ready }
        nonmutating set { unsafe header.pointee.ready = newValue }
    }

    var takeOffset: Int {
        get { unsafe header.pointee.takeOffset }
        nonmutating set { unsafe header.pointee.takeOffset = newValue }
    }

    /// Whether a writer appends to it.
    var isOpen: Bool {
        get { unsafe header.pointee.isOpen }
        nonmutating set { unsafe header.pointee.isOpen = newValue }
    }

    /// The next block with records ready, or the next free one.
    var next: PreparedBlock? {
        get { unsafe header.pointee.next }
        nonmutating set { unsafe header.pointee.next = newValue }
    }

    /// ``next``, which is then `nil`.
    func takeNext() -> PreparedBlock? {
        defer { next = nil }
        return next
    }

    #if DEBUG
    // The writer's injected faults and descriptor audit go with its files: a task-local isn't a lane's. Set while it opens the block,
    // when no lane has anything in it.
    var faults: SyscallFaults? { unsafe header.pointee.faults }
    var scope: DescriptorAudit.Scope? { unsafe header.pointee.scope }

    func takeTaskLocals() {
        unsafe header.pointee.faults = SyscallFaults.current
        unsafe header.pointee.scope = DescriptorAudit.scope
    }
    #endif

    /// Whether nothing in it is waited for or read: its writer may start again at the beginning.
    @inline(__always)
    var isIdle: Bool { unsafe header.pointee.unfinished.load(ordering: .acquiring) == 0 }

    /// The block's first byte: `byteCount` bytes from there are the block's; who reads and writes which part when is said at the type.
    @inline(__always)
    var base: UnsafeMutableRawPointer { unsafe header.pointee.base }

    /// The record at `offset` (written whole by ``append(_:at:)``).
    @inline(__always)
    func file(at offset: Int) -> PreparedFile {
        // Unsafe: loads a record. Safe: the offset is a record's (`append`'s, or the `end` of the one before it, once it's
        // published too), aligned to 16 bytes, within the block.
        unsafe base.load(fromByteOffset: offset, as: PreparedFile.self)
    }

    /// Writes a record at `offset`, its path and bytes being there already.
    @inline(__always)
    func append(_ file: PreparedFile, at offset: Int) {
        precondition(offset & 15 == 0 && offset >= 0 && file.end <= Self.byteCount, "a prepared file past its block")
        // Unsafe: stores the record. Safe: within the block (just checked; its path and bytes end at `file.end`, after
        // it), aligned, and the writer's own until it's published. The type is trivial: nothing to deinitialize there.
        unsafe (base + offset).storeBytes(of: file, as: PreparedFile.self)
    }

    /// `file`'s path, for a failure's message.
    func path(of file: PreparedFile) -> String {
        // Unsafe: the block's copy of the path as a C string. Safe: NUL-terminated (`WriterCore.prepareFile`), in a record
        // whose lane is the caller.
        unsafe PathRef(cString: (base + file.path).assumingMemoryBound(to: CChar.self)).string
    }
}

/// Blocks allocated together: an extraction takes twice as many each time it needs more, so a dozen allocations hold a gigabyte. Pages that
/// nobody writes to take no memory.
@safe
struct PreparedSlab {
    // Unsafe (throughout): one allocation: this head, the blocks' headers, and from the next page on the blocks. Safe: made whole by `init`, every
    // part within what it allocated, and given back once, by `free()`, its one owner's (the lanes') call.
    private struct Head {
        var next: PreparedSlab?
        var count: Int
    }

    private let head: UnsafeMutablePointer<Head>

    private static func headers(_ head: UnsafeMutablePointer<Head>) -> UnsafeMutablePointer<PreparedBlock.Header> {
        unsafe (UnsafeMutableRawPointer(head) + 64).assumingMemoryBound(to: PreparedBlock.Header.self)
    }

    /// The most blocks in one.
    static var maximumCount: Int { 64 }

    init(count: Int, next: PreparedSlab?) {
        precondition(1...Self.maximumCount ~= count && MemoryLayout<Head>.size <= 64 && MemoryLayout<PreparedBlock.Header>.alignment <= 64)
        let headerCount = (64 + count * MemoryLayout<PreparedBlock.Header>.stride + RawStorage.pageSize - 1) & ~(RawStorage.pageSize - 1)
        let memory = UnsafeMutableRawPointer.allocate(byteCount: headerCount + count * PreparedBlock.byteCount, alignment: RawStorage.pageSize)
        unsafe head = memory.initializeMemory(as: Head.self, repeating: Head(next: next, count: count), count: 1)
        let headers = unsafe (memory + 64).bindMemory(to: PreparedBlock.Header.self, capacity: count)
        for index in 0..<count {
            unsafe (headers + index).initialize(to: PreparedBlock.Header(base: memory + headerCount + index * PreparedBlock.byteCount))
        }
    }

    var count: Int { unsafe head.pointee.count }

    func block(_ index: Int) -> PreparedBlock {
        precondition(index >= 0 && index < count)
        return unsafe PreparedBlock(header: Self.headers(head) + index)
    }

    /// Frees it and its blocks: the next slab.
    func free() -> PreparedSlab? {
        let next = unsafe head.pointee.next
        unsafe Self.headers(head).deinitialize(count: count)
        unsafe head.deinitialize(count: 1)
        unsafe UnsafeMutableRawPointer(head).deallocate()
        return next
    }
}

extension WriterCore {
    /// The bytes a file `prepare` made `form` of takes in a block, its path `pathCount` bytes, its data `count`.
    func preparedNeed(_ form: Form, count: Int, pathCount: Int) -> Int {
        PreparedFile.need(pathCount: pathCount, byteCount: preparedByteCount(form, count: count))
    }

    private func preparedByteCount(_ form: Form, count: Int) -> Int {
        switch form {
        case .plain: count
        case let .inline(attributeCount, _): attributeCount
        case let .fork(forkCount, _): forkCount
        case .batches: preconditionFailure("only files of one batch are prepared")
        }
    }

    /// Puts a whole file `prepare` made `form` of (its path in the path buffer, `pathCount` bytes) into `block` at
    /// `offset`, its writer's and not published: what it needs is copied there. `data` is the file's `count` bytes (or
    /// `nil`), read for a plain file only, during the call. The caller made sure of ``preparedNeed(_:count:pathCount:)``
    /// bytes.
    ///
    /// - Returns: The record, not in the block yet: the writer adds the job's numbers and appends it when the source is
    ///   done.
    mutating func prepareFile(
        _ form: Form, data: UnsafeRawPointer?, count: Int, in block: PreparedBlock, at offset: Int, directory: Int32, leaf: Int, pathCount: Int,
        metadata: EntryMetadata, finalMode: mode_t, deferred: Bool, attributes: AttributeBlob, identity: Int, writer: Int
    ) -> PreparedFile {
        let byteCount = preparedByteCount(form, count: count)
        let stored: PreparedFile.Form = switch form {
        case .plain, .batches: .plain
        case let .inline(_, codec): .inline(codec)
        case let .fork(_, codec): .fork(codec)
        }
        let pathOffset = offset + MemoryLayout<PreparedFile>.size
        let bytesOffset = pathOffset + pathCount + 1
        let end = offset + PreparedFile.need(pathCount: pathCount, byteCount: byteCount)
        precondition(offset >= 0 && pathCount >= 0 && byteCount >= 0 && end <= PreparedBlock.byteCount, "a prepared file past its block")
        // Unsafe: the block's base pointer, kept for this call. Safe: everything below is within `offset..<end`, in the block
        // (just checked), and the writer's own until the record is published.
        let base = unsafe block.base
        // Unsafe: copies the path and its NUL. Safe: the path buffer holds `pathCount` bytes and a NUL (`pop`, or
        // `setPath`), a separate allocation.
        unsafe (base + pathOffset).copyMemory(from: path, byteCount: pathCount + 1)
        if byteCount > 0 {
            switch stored {
            case .plain:
                // Unsafe: copies the file's bytes. Safe: `data` is `count` readable bytes (the caller's contract; not `nil`, as
                // `count > 0`).
                if let data = unsafe data { unsafe (base + bytesOffset).copyMemory(from: data, byteCount: byteCount) }
            case .inline, .fork:
                // Unsafe: copies the attribute or fork `prepare` wrote at the output's start. Safe: `byteCount` bytes there (the
                // form's count), in the core's output, a separate allocation.
                unsafe (base + bytesOffset).copyMemory(from: output.base, byteCount: byteCount)
            case .folderQuarantine:
                break
            }
        }
        return PreparedFile(
            directory: directory, leaf: leaf, path: pathOffset, bytes: bytesOffset, byteCount: byteCount, size: count, form: stored,
            finalMode: finalMode, metadata: metadata, deferred: deferred, attributes: attributes, identity: identity, writer: writer, end: end
        )
    }

    /// Makes prepared file `file` of `block` (any writer's: this core's path buffer isn't used): creates it, writes its
    /// stored form, sets its attributes, closes it. A file system lane's work.
    ///
    /// - Parameter failure: Set to what kept its extended attributes from being set: the file is made all the same
    ///   (``finish(_:metadata:mode:compressed:deferred:attributes:)``).
    /// - Returns: How it's stored (``StoredForm/skipped`` if something was there and the policy is
    ///   ``ExistingItemPolicy/skip``).
    mutating func makePrepared(_ file: PreparedFile, in block: PreparedBlock, identities: FileIdentities?, failure: inout DiskError?) throws(DiskError) -> StoredForm {
        // Unsafe: the block's base pointer, kept for this call. Safe: only the record's path and bytes, which `prepareFile`
        // copied there, are read through it, and the block isn't written there again before this file is finished.
        let base = unsafe block.base
        // The core names files from its path buffer: the file's own path in the block while it's made, then the core's
        // buffer again.
        let own = unsafe path
        // Unsafe: points the path at the block's copy. Safe: `prepareFile` copied the path and its NUL there, and the block
        // outlives this call; `path` is restored before this returns (the `defer`).
        unsafe path = base + file.path
        defer { unsafe path = own }
        let descriptor = try create(directory: file.directory, leaf: file.leaf, mode: file.finalMode)
        guard descriptor >= 0 else { return .skipped }
        if file.identity >= 0, let identities {
            var info = stat()
            if Sys.fstat(descriptor, &info) == 0 { identities.record(file.identity, info) }
        }
        do throws(DiskError) {
            // Unsafe: the stored bytes' address. Safe: `byteCount` bytes `prepareFile` copied there, in the block.
            let bytes = unsafe UnsafeRawPointer(base + file.bytes)
            let compressed: Bool
            let stored: StoredForm
            switch file.form {
            case .plain:
                // Unsafe: the file's bytes to `writeFully`. Safe: as above, read during the call.
                if file.byteCount > 0 { try unsafe FileIO.writeFully(descriptor, bytes, count: file.byteCount, at: 0, path: pathRef) }
                compressed = false
                stored = .plain
            case .inline:
                // Unsafe: the attribute's bytes to `setAttribute`. Safe: as above, read during the call.
                try unsafe setAttribute(descriptor, Decmpfs.attribute, bytes, count: file.byteCount, position: 0)
                compressed = true
                stored = .inline
            case let .fork(codec):
                // Unsafe: the fork's bytes to `setAttribute`. Safe: as above, read during the call.
                try unsafe setAttribute(descriptor, Decmpfs.resourceFork, bytes, count: file.byteCount, position: 0)
                try setHeader(descriptor, type: codec.types.fork, size: file.size)
                compressed = true
                stored = .resourceFork
            case .folderQuarantine:
                preconditionFailure("a folder made as a file")
            }
            failure = try finish(
                descriptor, metadata: file.metadata, mode: file.finalMode, compressed: compressed, deferred: file.deferred, attributes: file.attributes
            )
            Sys.close(descriptor)
            return stored
        } catch {
            abandon(descriptor, directory: file.directory, leaf: file.leaf)
            throw error
        }
    }
}

/// What makes prepared files on a lane: the extraction's context, without its source's type.
protocol PreparedMaking: AnyObject, Sendable {
    /// Makes `file` of `block` with `core` (a lane's, or the writer's own), finishes its state, and counts it; after a stop, does
    /// what ``drop(_:)`` does. Its failure is its own, recorded with its path and tag.
    func make(_ file: PreparedFile, in block: PreparedBlock, core: inout WriterCore)
    /// `file` isn't made, since the extraction stopped.
    func drop(_ file: PreparedFile)
}

extension ExtractionContext: PreparedMaking {
    func make(_ file: PreparedFile, in block: PreparedBlock, core: inout WriterCore) {
        // (What waits for it has been told that the extraction stopped, and no pass comes after it.)
        guard !isStopped else { return drop(file) }
        if case .folderQuarantine = file.form { return markFolder(file, in: block) }
        var stored: StoredForm?
        do throws(DiskError) {
            var failure: DiskError?
            stored = try core.makePrepared(file, in: block, identities: identities, failure: &failure)
            // Made all the same, without what couldn't be set.
            if let failure { fail(.disk(failure), path: block.path(of: file), tag: file.tag) }
        } catch {
            fail(.disk(error), path: block.path(of: file), tag: file.tag)
        }
        if let stored {
            counters.count(stored, bytes: file.size)
            let slot = options.progress?.slot(file.writer + 1)
            if stored != .skipped {
                slot?.addFile(bytes: file.size, size: file.size, stored: file.storedSize)
            } else {
                // Something kept there: done all the same, its bytes with it; nothing stored.
                slot?.add(entries: 1, bytes: file.size)
            }
        }
        let made = stored.map { $0 != .skipped } ?? false
        if !made { noteNotMade(file.order) }
        if file.sequence >= 0 { jobStates?.finish(file.sequence, made: made) }
    }

    /// A file that isn't made is nothing (what there was when the extraction stopped stays as it is); a folder is there, and still gets
    /// the quarantine (``Planner/quarantineFoldersLeft()``).
    func drop(_ file: PreparedFile) {
        guard case .folderQuarantine = file.form else { return }
        foldersLeft.withLock { $0.append(file.order) }
    }

    /// Gives a folder the quarantine. A failure isn't one yet: the folder is listed, and the directory pass does it as it does where
    /// this way isn't taken, and reports what fails then (``Planner/unmarkedFolders()``).
    private func markFolder(_ file: PreparedFile, in block: PreparedBlock) {
        guard let quarantine = destination.options.quarantine else { return }
        // Unsafe: the block's copy of the full path as a C string. Safe: NUL-terminated (`Planner.quarantineLater`), in a record whose
        // lane is the caller.
        let code = unsafe quarantine.apply(path: (block.base + file.path).assumingMemoryBound(to: CChar.self))
        guard code != nil else { return }
        foldersLeft.withLock { $0.append(file.order) }
        leavesFolders.store(true, ordering: .relaxed)
    }
}
