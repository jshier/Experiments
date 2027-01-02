import Bytes
import BytesCompressionAsync
import Disk

/// Receives an Apple Archive stream's entries as the walker finds them, in order.
///
/// Spans are of segment buffers, for the call: a sink that keeps bytes past it retains their buffer through the pool
/// and finds them again by buffer and offset.
protocol ArchiveSink: ~Copyable {
    /// The most an entry's extended attributes and ACL may take together: the walker refuses a header declaring more
    /// (``AppleArchive/parseHeader(_:maximumMetadataByteCount:)``), before any of it is passed on.
    var maximumMetadataByteCount: Int { get }
    /// An entry's header: `header` is its bytes, in buffer `buffer`. (Never waits. An `async` call would cost a frame of the task's
    /// allocator for every entry; so a sink whose other methods never wait has plain functions for them too.)
    mutating func entry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int) throws(AEAError)
    /// A piece of the current entry's file contents, at `fileOffset` in the file: `bytes`, `offset` bytes from buffer
    /// `buffer`'s segment base.
    nonisolated(nonsending) mutating func data(_ bytes: RawSpan, offset: Int, fileOffset: Int, buffer: Int, segment: Int) async throws(AEAError)
    /// The current entry's map: a sparse file (``AAEntryHeader/isSparse``), given before any of its data and after its blobs. A
    /// sink that keeps it past ``endEntry()`` has the walker allocate the next one.
    nonisolated(nonsending) mutating func sparse(_ map: SparseMap) async throws(AEAError)
    /// A piece of a sparse file's stored bytes, `storedOffset` bytes into them (the map says where they go), as
    /// ``data(_:offset:fileOffset:buffer:segment:)`` gives an ordinary file's: that's never called for one.
    nonisolated(nonsending) mutating func sparseData(_ bytes: RawSpan, offset: Int, storedOffset: Int, buffer: Int, segment: Int) async throws(AEAError)
    /// An entry whose data can't be read, though what follows it can (a sparse file whose map is wrong): called instead of
    /// ``entry(_:header:buffer:)``, once its data has gone by, then ``endEntry()``. By default it ends the walk, thrown.
    mutating func damagedEntry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int, _ problem: AEAError) throws(AEAError)
    /// A piece of one of the current entry's metadata blobs, `offset` bytes into it.
    mutating func metadata(_ blob: AAMetadataBlob, _ bytes: RawSpan, offset: Int) throws(AEAError)
    /// The current entry's blobs are complete.
    nonisolated(nonsending) mutating func endEntry() async throws(AEAError)
    /// Extended attributes and an ACL for the entry at `path`, from an AppleDouble entry that isn't next to it (`ditto`'s
    /// cpio puts `._NAME` after `NAME`): applied after the files are written.
    mutating func attachments(attributes: RawSpan, accessControlList: RawSpan, toPath path: RawSpan) throws(AEAError)
    /// The largest `._NAME` AppleDouble entry the tar and cpio walkers merge into the entry it belongs to (as
    /// attributes or attachments): a larger one, or any with 0, is an entry of its own. By default
    /// ``maximumMetadataByteCount``.
    var maximumAppleDoubleByteCount: Int { get }
    /// The next entry's header starts at `offset` in the decoded stream: called just before ``entry(_:header:buffer:)``
    /// for entries read in place (not a cpio hard link's names held until its data), for readers that record where
    /// entries are. By default nothing.
    mutating func entryStarts(at offset: Int)
    /// Whether the sink wants nothing more of the stream: read after each ``endEntry()`` by the walkers whose formats
    /// can't carry an entry's attributes after it (Apple Archive, a `.xip`'s cpio), which then stop as if the stream had
    /// ended there (the caller stops the decoding). tar and other cpio walks never ask: a `._NAME` can come anywhere.
    /// By default `false`.
    var isWalkComplete: Bool { get }
}

extension ArchiveSink where Self: ~Copyable {
    var maximumAppleDoubleByteCount: Int { maximumMetadataByteCount }
    @inline(__always) mutating func entryStarts(at offset: Int) {}
    var isWalkComplete: Bool { false }
    mutating func damagedEntry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int, _ problem: AEAError) throws(AEAError) {
        throw problem
    }
}

/// The blobs an entry may carry besides its contents.
enum AAMetadataBlob: Sendable {
    /// `XAT`: extended attributes, entries of u32 size (the entry's, itself included), NUL-terminated name, value.
    case extendedAttributes
    /// `ACL`: access control entries, each u32 size, type, u64 flags, u64 permissions, qualifier type, qualifier.
    case accessControlList
}

/// Reads one format's entries out of a decoded stream, in order, into a sink.
///
/// Called as `any StreamWalker` (``StreamFormat/walker(files:)``), so that each walker is in the program once, however many sinks
/// there are: a generic method called that way can't be copied for each. A walker handles headers; what's done for every byte
/// is the sink's and the decoders'. (Specialized for every source and sink, the five of them were 1.9 MB of `unwrap`, and
/// most of it never ran: RESULTS.md, 2027-01-01.)
protocol StreamWalker {
    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError)
}

/// Walks the Apple Archive stream across segments: headers, then each entry's blobs, routed to a sink.
///
/// Headers that cross a segment's end are made contiguous by copying their first bytes into the next buffer's
/// carry region; file contents are never copied (the sink gets spans of the buffers). Once the sink says it wants
/// nothing more (``ArchiveSink/isWalkComplete``, asked after each entry ends), the walk returns at that boundary.
struct ArchiveWalker: StreamWalker {
    nonisolated(nonsending) func walk<Sink: ArchiveSink & ~Copyable>(_ source: any ChunkSource, into sink: inout Sink) async throws(AEAError) {
        let pool = source.pool
        var position = 0 // In the stream.
        var inHeader = true
        var entry = AAEntryHeader()
        var blobsStart = 0
        var blobsEnd = 0
        // The previous chunk, held until the next one has its partial header (the lease releases its buffer).
        var previous: DecodedBlock?
        var previousStart = 0 // The previous chunk's offset in the stream.
        var carry = 0 // Bytes of a partial header at the end of the previous chunk.
        var streamEnd = 0
        let maximumMetadataByteCount = sink.maximumMetadataByteCount
        while let chunk = try await source.nextBlock() {
            let buffer = chunk.buffer.index, segment = chunk.index
            let start = chunk.rawOffset
            let end = start + chunk.rawSize
            streamEnd = end
            if carry > 0, let from = previous?.buffer.index {
                // The partial header goes just before this chunk's bytes. `carry` is under the carry region's size
                // (a header is at most 65,535 bytes), and the previous buffer is still held.
                pool.carry(carry, from: from, at: position - previousStart, to: buffer)
                carry = 0
            }
            previousStart = start
            previous = consume chunk // Releases the one before.

            // Stream positions from `start - carry` to `end` are at `p - start` in the buffer.
            while true {
                if inHeader {
                    let available = end - position
                    if available == 0 { break }
                    if available < AppleArchive.minimumHeaderByteCount {
                        carry = available
                        break
                    }
                    let count = try AppleArchive.headerByteCount(pool.bytes(buffer, at: position - start, count: AppleArchive.minimumHeaderByteCount))
                    if available < count {
                        carry = available
                        break
                    }
                    let header = pool.bytes(buffer, at: position - start, count: count)
                    entry = try AppleArchive.parseHeader(header, maximumMetadataByteCount: maximumMetadataByteCount)
                    sink.entryStarts(at: position)
                    try sink.entry(entry, header: header, buffer: buffer)
                    position += count
                    if entry.blobByteCount == 0 {
                        try await sink.endEntry()
                        // At an entry's end: stopped, as at the stream's end (nothing carried, nothing half-read).
                        if sink.isWalkComplete { return }
                        continue
                    }
                    inHeader = false
                    blobsStart = position
                    blobsEnd = position + entry.blobByteCount
                }
                let stop = min(blobsEnd, end)
                if let data = entry.data, !data.isEmpty {
                    let dataStart = blobsStart + data.offset
                    let low = max(position, dataStart), high = min(stop, dataStart + data.count)
                    if low < high {
                        try await sink.data(
                            pool.bytes(buffer, at: low - start, count: high - low), offset: low - start, fileOffset: low - dataStart,
                            buffer: buffer, segment: segment
                        )
                    }
                }
                if let blob = entry.extendedAttributes, !blob.isEmpty {
                    let blobStart = blobsStart + blob.offset
                    let low = max(position, blobStart), high = min(stop, blobStart + blob.count)
                    if low < high {
                        try sink.metadata(.extendedAttributes, pool.bytes(buffer, at: low - start, count: high - low), offset: low - blobStart)
                    }
                }
                if let blob = entry.accessControlList, !blob.isEmpty {
                    let blobStart = blobsStart + blob.offset
                    let low = max(position, blobStart), high = min(stop, blobStart + blob.count)
                    if low < high {
                        try sink.metadata(.accessControlList, pool.bytes(buffer, at: low - start, count: high - low), offset: low - blobStart)
                    }
                }
                position = stop
                guard position == blobsEnd else { break }
                try await sink.endEntry()
                if sink.isWalkComplete { return }
                inHeader = true
            }
        }
        guard inHeader, carry == 0, position == streamEnd else {
            throw .invalidArchive(AEAError.endsInAnEntry)
        }
    }
}
