public import Bytes
public import BytesAsync
public import BytesCompression

/// A run of a mapped archive's bytes that is one entry's contents, by itself: where it is, how it's compressed, and what
/// size it decodes to.
public struct Payload: Sendable, Hashable {
    /// The packed bytes' place in the file.
    public var range: Range<Int>
    /// Their format, or `nil` for stored bytes.
    public var format: DecompressionFormat?
    /// The size the archive states. It's never believed for memory: contents come in pieces of at most 8 MiB.
    public var size: Int

    public init(range: Range<Int>, format: DecompressionFormat?, size: Int) {
        self.range = range
        self.format = format
        self.size = size
    }
}

/// Why a ``Payload`` can't be read.
public enum PayloadError: Error, Sendable, Hashable {
    /// The packed bytes aren't all in the file, or end before the contents do.
    case truncated
    /// They decode to another size than the one stated.
    case size(expected: Int, actual: Int)
    /// They aren't valid.
    case decoding(BytesError)
    /// The task was cancelled.
    case cancelled
}

/// Reads archives' payloads a piece at a time, each piece checksummed and given to a body: a writer's file, two forks
/// inside one stream, or nothing (verification). For formats whose entries are compressed each on its own (LHA; ZIP and
/// classic StuffIt have the same loops of their own).
///
/// One per writer (``WriterLocal``) or worker, reused for every entry: its decoders and buffers are made for the first
/// compressed payload. A class, so that a payload of 4 MiB or more can be decoded by a child task into one buffer while the
/// body has the other.
///
/// ```swift
/// let pump = pumps.slot(for: output).value
/// let crc = try await pump.pump(payload, of: file, checksum: CRC16ARC.self, failure: { .source(.payload($0)) }) { piece in
///     try await EntryError.fromDisk { () throws(DiskError) in try await output.write(piece) }
/// }
/// guard crc == expected else { throw … }     // after the last write: a throw removes the file
/// ```
///
/// Synchronous readers call ``begin(_:of:)`` and then ``next(into:)`` themselves.
@safe
public final class PayloadPump: @unchecked Sendable {
    // Unchecked: one task at a time uses it. While a large payload is pumped, its child task alone decodes; the body reads
    // only a chunk the child handed over, whose buffer it doesn't write until the next is taken (`AsyncHandoff`).

    /// Contents at least this large are decoded beside the body (what ZIP's extraction measured best).
    @inlinable public static var defaultOverlapThreshold: Int { 4 << 20 }
    @usableFromInline let overlapThreshold: Int
    private let chunkSize: Int
    /// Stored contents' pieces: checksummed just before each is written.
    static var storedPieceSize: Int { 8 << 20 }

    /// Some of the contents, valid until the next call into the same buffer (stored contents: while the file is mapped).
    @unsafe
    public struct Chunk: @unchecked Sendable {
        // Unchecked: the bytes are read by whoever has the chunk, while nothing writes them (the pump's comment).
        /// The bytes; empty only for empty contents.
        public let bytes: UnsafeRawBufferPointer
        /// They're the contents' last.
        public let isLast: Bool
    }

    private var chunks: ChunkedDecompressor?
    /// Keeps the current payload's bytes mapped.
    private var file: MappedFile?
    private var stored = unsafe UnsafeRawBufferPointer(start: nil, count: 0)
    private var isStored = true
    private var position = 0
    /// Where the current payload ends in ``file``.
    private var end = 0
    /// Most formats decode faster than a cold file's pages come one fault at a time.
    private var readAhead: MappedFile.ReadAhead

    /// Creates a pump; it allocates nothing until a compressed payload.
    ///
    /// - Parameter readsWhole: This pump and those beside it read nearly all of the file between them (every entry is
    ///   extracted): small entries are read ahead too (``MappedFile/ReadAhead/readsWhole``).
    public init(readsWhole: Bool = false) {
        readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        overlapThreshold = Self.defaultOverlapThreshold
        chunkSize = ChunkedDecompressor.defaultChunkSize
    }

    /// A pump of other sizes, for tests to reach every path with little data.
    package init(overlapThreshold: Int, chunkSize: Int) {
        readAhead = MappedFile.ReadAhead()
        self.overlapThreshold = overlapThreshold
        self.chunkSize = chunkSize
    }

    /// Starts reading `payload`.
    ///
    /// - Throws: ``PayloadError/truncated`` if it isn't within the file; ``PayloadError/size(expected:actual:)`` for
    ///   stored bytes of another size; ``PayloadError/decoding(_:)`` for a format whose limits it exceeds.
    /// - Precondition: `payload.size` isn't negative.
    public func begin(_ payload: Payload, of file: MappedFile) throws(PayloadError) {
        precondition(payload.size >= 0, "A negative size")
        guard payload.range.lowerBound >= 0, payload.range.upperBound <= file.bytes.byteCount else { throw .truncated }
        self.file = file
        end = payload.range.upperBound
        // Unsafe: a pointer into the mapping. Safe: within it (just checked), and the pump keeps the file until the next
        // payload.
        let bytes = unsafe file.buffer(payload.range)
        guard let format = payload.format else {
            guard payload.range.count == payload.size else { throw .size(expected: payload.size, actual: payload.range.count) }
            isStored = true
            unsafe stored = bytes
            position = 0
            return
        }
        isStored = false
        if chunks == nil { chunks = ChunkedDecompressor(chunkSize: chunkSize) }
        // Unsafe: lends the mapping's bytes to the decompressor. Safe: as above.
        unsafe chunks!.borrowInput(bytes)
        do throws(BytesError) {
            try chunks!.start(format, decodedSize: payload.size)
        } catch {
            throw .decoding(error)
        }
    }

    /// The payload's bytes not yet read.
    private var unreadCount: Int {
        if isStored { return unsafe stored.count &- position }
        switch chunks {
        case let .some(chunks): return unsafe chunks.pendingInput.count
        case .none: return 0
        }
    }

    /// The next piece of the contents, decoded into buffer `index` (0 or 1; the other's last chunk stays valid).
    ///
    /// - Throws: ``PayloadError/truncated``, ``PayloadError/decoding(_:)``.
    @unsafe
    public func next(into index: Int = 0) throws(PayloadError) -> Chunk {
        if let file { readAhead.advance(file, from: end &- unreadCount, to: end) }
        if isStored {
            let end = min(unsafe stored.count, position &+ Self.storedPieceSize)
            // Unsafe: a part of the stored bytes. Safe: within them.
            let piece = unsafe UnsafeRawBufferPointer(rebasing: stored[position..<end])
            position = end
            return unsafe Chunk(bytes: piece, isLast: end == stored.count)
        }
        do throws(BytesError) {
            // Unsafe: a chunk of the decompressor's buffer. Safe: handed on with its rule.
            if case let .chunk(bytes, finished) = try unsafe chunks!.nextChunk(into: index) { return unsafe Chunk(bytes: bytes, isLast: finished) }
        } catch {
            throw error == .insufficientData ? .truncated : .decoding(error)
        }
        // Borrowed input never asks for more: it throws.
        throw .truncated
    }

    /// Reads `payload` for a content reader, synchronously: `piece` is given the bytes of `part` (a fork, or all of them)
    /// that `window` wants, and every byte read goes into `checksum` where `updates`. Stops where the window is done.
    ///
    /// - Returns: How reading ended; `.continue` means the whole payload was read.
    /// - Throws: ``PayloadError/size(expected:actual:)`` if the contents aren't `payload.size` bytes,
    ///   ``PayloadError/cancelled``, and what ``begin(_:of:)`` and ``next(into:)`` throw.
    @export(implementation)
    public func give<Checksum: RunningChecksum>(
        _ payload: Payload, of file: MappedFile, part: Range<Int>, into window: inout ContentWindow, checksum: inout Checksum,
        updates: Bool, _ piece: (RawSpan) -> ContentFlow
    ) throws(PayloadError) -> ContentWindow.Outcome {
        try begin(payload, of: file)
        var position = 0
        var outcome = ContentWindow.Outcome.continue
        while true {
            if position > 0, Task.isCancelled { throw .cancelled }
            // Unsafe: a chunk of the pump's, or of the mapping. Safe: read before the next call into the pump.
            let chunk = try unsafe next()
            let bytes = unsafe RawSpan(_unsafeBytes: chunk.bytes)
            let start = position
            position += bytes.byteCount
            guard position <= payload.size else { throw .size(expected: payload.size, actual: position) }
            if updates { checksum.update(bytes) }
            let given = part.clamped(to: start..<position)
            if outcome == .continue, !given.isEmpty || part.isEmpty && start == 0 {
                outcome = window.give(bytes.extracting((given.lowerBound - start)..<(given.upperBound - start)), to: piece)
            }
            // The rest is still read for its checksum, which covers all of it.
            if unsafe outcome != .continue || chunk.isLast { break }
        }
        if outcome == .continue, position != payload.size { throw .size(expected: payload.size, actual: position) }
        return outcome
    }

    /// Reads `payload`, giving `body` each piece of its contents in order, and returns their checksum (for the caller to
    /// compare: `body` has had every byte by then).
    ///
    /// Contents of ``defaultOverlapThreshold`` bytes or more are decoded by a child task while `body` works on the piece before.
    /// It stops between pieces when the task is cancelled, or `body` throws.
    ///
    /// - Parameters:
    ///   - payload: What to read.
    ///   - file: The mapped file it's in.
    ///   - checksum: The checksum to compute.
    ///   - overlaps: `false` to decode on this task whatever the size: for callers that already keep every core busy.
    ///   - failure: The caller's error for one of the pump's.
    ///   - body: Given each piece, which is valid during the call.
    /// - Returns: The contents' checksum.
    /// - Throws: `failure`'s errors, ``PayloadError/size(expected:actual:)`` among them if the contents aren't
    ///   `payload.size` bytes; `body`'s.
    @export(implementation)
    public nonisolated(nonsending) func pump<Checksum: RunningChecksum, Failure: Error>(
        _ payload: Payload, of file: MappedFile, checksum _: Checksum.Type, overlaps: Bool = true,
        failure: (PayloadError) -> Failure, _ body: (RawSpan) async throws(Failure) -> Void
    ) async throws(Failure) -> Checksum.Value {
        do throws(PayloadError) { try begin(payload, of: file) } catch { throw failure(error) }
        var checksum = Checksum()
        var produced = 0
        if overlaps, payload.format != nil, payload.size >= overlapThreshold {
            try await pumpOverlapped(payload, checksum: &checksum, produced: &produced, failure: failure, body)
        } else {
            while true {
                if produced > 0, Task.isCancelled { throw failure(.cancelled) }
                let chunk: Chunk
                do throws(PayloadError) { unsafe chunk = try unsafe next() } catch { throw failure(error) }
                try await unsafe take(chunk, of: payload, checksum: &checksum, produced: &produced, failure: failure, body)
                if unsafe chunk.isLast { break }
            }
        }
        guard produced == payload.size else { throw failure(.size(expected: payload.size, actual: produced)) }
        return checksum.value
    }

    /// Counts, checksums, and hands on a chunk.
    @unsafe @export(implementation) @inline(__always)
    nonisolated(nonsending) func take<Checksum: RunningChecksum, Failure: Error>(
        _ chunk: Chunk, of payload: Payload, checksum: inout Checksum, produced: inout Int,
        failure: (PayloadError) -> Failure, _ body: (RawSpan) async throws(Failure) -> Void
    ) async throws(Failure) {
        // Unsafe: the chunk's bytes. Safe: nothing writes them during this call (the chunk's rule).
        let bytes = unsafe RawSpan(_unsafeBytes: chunk.bytes)
        guard bytes.byteCount > 0 else { return }
        produced &+= bytes.byteCount
        guard produced <= payload.size else { throw failure(.size(expected: payload.size, actual: produced)) }
        checksum.update(bytes)
        try await body(bytes)
    }

    /// ``pump(_:of:checksum:overlaps:failure:_:)``'s large contents: a child task decodes into one buffer while the body has
    /// the other.
    @export(implementation)
    nonisolated(nonsending) func pumpOverlapped<Checksum: RunningChecksum, Failure: Error>(
        _ payload: Payload, checksum: inout Checksum, produced: inout Int, failure: (PayloadError) -> Failure,
        _ body: (RawSpan) async throws(Failure) -> Void
    ) async throws(Failure) {
        // Unsafe (here and below): a handoff of chunks, which are pointers into the decompressor's buffers. Safe: the
        // producer decodes into the other buffer until the consumer has taken the next chunk.
        let handoff = unsafe AsyncHandoff<Chunk>()
        // The child returns its error as a value, and the consumer's comes out as the group's result: a thrown one would be
        // boxed. (The throwing group, as ZIP's: the non-throwing one measured a malloc more.)
        let error = try? await withThrowingTaskGroup(of: PayloadError?.self) { group -> Failure? in
            group.addTask { await unsafe self.decode(into: handoff) }
            do throws(Failure) {
                while let chunk = await unsafe handoff.receive() {
                    try await unsafe take(chunk, of: payload, checksum: &checksum, produced: &produced, failure: failure, body)
                }
            } catch {
                unsafe handoff.fail()
                group.cancelAll()
                return error
            }
            for try await error in group {
                if let error { return failure(error) }
            }
            return nil
        }
        if let error { throw error }
    }

    /// The child task's side: decodes every chunk and hands it over.
    ///
    /// - Returns: Why it stopped, `nil` at the end or when the consumer failed.
    @usableFromInline
    func decode(into handoff: AsyncHandoff<Chunk>) async -> PayloadError? {
        defer { unsafe handoff.close() }
        var index = 0
        while true {
            if Task.isCancelled { return .cancelled }
            let chunk: Chunk
            do throws(PayloadError) { unsafe chunk = try unsafe next(into: index) } catch { return error }
            if unsafe !chunk.bytes.isEmpty {
                // Returns once the consumer is done with the chunk before and has this one: the other buffer is free.
                guard await unsafe handoff.send(chunk) else { return nil }
                index ^= 1
            }
            if unsafe chunk.isLast { return nil }
        }
    }
}
