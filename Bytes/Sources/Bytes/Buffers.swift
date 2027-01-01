// Moving bytes between spans and buffers without unsafe code in the caller: copies into a span or an output
// span, a span over an output's free capacity, an output span over an existing array, and a buffer that
// fills at its end and drains from its front.
//
// The standard library (Swift 6.4) has no safe copy from a `RawSpan` into a `MutableRawSpan` or an
// `OutputRawSpan`, and no safe access to an output span's free capacity, so every codec, pipeline stage, and
// socket buffer here wrote its own `withUnsafeMutableBytes` and `copyMemory`. These do it once, checked.

// MARK: - Copying into spans

public extension MutableRawSpan {
    /// Copies all of `source` into these bytes, starting at `offset`.
    ///
    /// ```swift
    /// var span = window.mutableSpan
    /// span.copyBytes(from: input.extracting(consumed..<(consumed + count)), toByteOffset: windowEnd)
    /// ```
    ///
    /// Short copies (up to 64 bytes) are inline loads and stores, longer ones `memmove`, as
    /// ``GenericBytesWriter/write(_:)-(RawSpan)`` does.
    ///
    /// - Parameters:
    ///   - source: The bytes to copy.
    ///   - offset: Where the copy starts.
    /// - Precondition: `offset` is 0 or more, and `source` fits from there.
    @inlinable @inline(__always)
    mutating func copyBytes(from source: RawSpan, toByteOffset offset: Int) {
        precondition(offset >= 0 && source.byteCount <= byteCount &- offset, "Copying past the end of a span")
        // Unsafe: unchecked stores. Safe: the precondition covers `offset ..< offset + source.byteCount`.
        unsafe BytesWriter._copyBytes(source, to: &self, at: offset)
    }

    /// Copies the bytes in `range` to `offset`, within these bytes. The two ranges may overlap: moving a
    /// buffer's unread bytes to its front, or a window's history.
    ///
    /// ```swift
    /// span.copyBytes(within: (windowEnd - history)..<windowEnd, toByteOffset: 0)
    /// ```
    ///
    /// - Parameters:
    ///   - range: The bytes to copy.
    ///   - offset: Where the copy starts.
    /// - Precondition: `range` is within the span, and `range.count` bytes fit from `offset`.
    @inlinable
    mutating func copyBytes(within range: Range<Int>, toByteOffset offset: Int) {
        precondition(range.lowerBound >= 0 && range.upperBound <= byteCount, "Copying from outside a span")
        precondition(offset >= 0 && range.count <= byteCount &- offset, "Copying past the end of a span")
        guard !range.isEmpty else { return }
        // Unsafe: `memmove` within the span. Safe: both ranges are inside it (checked above), and `copyMemory`
        // allows them to overlap.
        withUnsafeMutableBytes { buffer in
            unsafe buffer.baseAddress!.advanced(by: offset)
                .copyMemory(from: buffer.baseAddress!.advanced(by: range.lowerBound), byteCount: range.count)
        }
    }
}

public extension MutableSpan where Element == UInt8 {
    /// Copies all of `source` into these bytes, starting at `offset`: as
    /// ``Swift/MutableRawSpan/copyBytes(from:toByteOffset:)``, for an array's or a `UniqueArray`'s
    /// `mutableSpan`.
    ///
    /// - Parameters:
    ///   - source: The bytes to copy.
    ///   - offset: Where the copy starts.
    /// - Precondition: `offset` is 0 or more, and `source` fits from there.
    @inlinable @inline(__always)
    mutating func copyBytes(from source: RawSpan, toByteOffset offset: Int) {
        var bytes = MutableRawSpan(mutating: &self)
        bytes.copyBytes(from: source, toByteOffset: offset)
    }

    /// Copies the bytes in `range` to `offset`, within these bytes; the ranges may overlap. As
    /// ``Swift/MutableRawSpan/copyBytes(within:toByteOffset:)``.
    ///
    /// - Parameters:
    ///   - range: The bytes to copy.
    ///   - offset: Where the copy starts.
    /// - Precondition: `range` is within the span, and `range.count` bytes fit from `offset`.
    @inlinable
    mutating func copyBytes(within range: Range<Int>, toByteOffset offset: Int) {
        var bytes = MutableRawSpan(mutating: &self)
        bytes.copyBytes(within: range, toByteOffset: offset)
    }
}

// MARK: - Output spans

public extension OutputRawSpan {
    /// Appends all of `bytes`.
    ///
    /// ```swift
    /// let count = min(pending.byteCount, output.freeCapacity)
    /// output.append(copying: pending.extracting(0..<count))
    /// ```
    ///
    /// Short copies (up to 64 bytes) are inline loads and stores, longer ones `memmove`.
    ///
    /// - Parameter bytes: The bytes to append.
    /// - Precondition: `bytes` fits the free capacity.
    @inlinable @inline(__always)
    mutating func append(copying bytes: RawSpan) {
        precondition(bytes.byteCount <= freeCapacity, "Appending more bytes than an output span has room for")
        // Unsafe: a span over the free capacity, which no safe API exposes, and unchecked stores into it. Safe:
        // the span covers exactly the free capacity and ends with the closure, `bytes` fits it (checked above),
        // and exactly its bytes are counted as initialized.
        unsafe withUnsafeMutableBytes { buffer, initializedCount in
            var free = unsafe MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: buffer[initializedCount...]))
            unsafe BytesWriter._copyBytes(bytes, to: &free, at: 0)
            initializedCount &+= bytes.byteCount
        }
    }

    /// Appends all of `bytes`.
    ///
    /// - Parameter bytes: The bytes to append.
    /// - Precondition: `bytes` fits the free capacity.
    @inlinable @inline(__always)
    mutating func append(copying bytes: Span<UInt8>) {
        append(copying: bytes.bytes)
    }

    /// Appends `group`'s `T.byteCount` bytes, in order: a tag or separator written as its bytes.
    ///
    /// ```swift
    /// output.append(Byte2(ascii: "\r\n"))
    /// ```
    ///
    /// The standard library's `append(_:as:)` can't take a byte group safely (a group isn't
    /// `ConvertibleToBytes`, and a 3-, 5-, 6-, or 7-byte group's storage is wider than its bytes); this
    /// stores exactly its bytes, as a writer's ``GenericBytesWriter/write(_:)-(T)`` does.
    ///
    /// - Parameter group: The bytes to append.
    /// - Precondition: `group` fits the free capacity.
    @inlinable @inline(__always)
    mutating func append<T: ByteGroup>(_ group: T) {
        precondition(T.byteCount <= freeCapacity, "Appending more bytes than an output span has room for")
        // Unsafe: a span over the free capacity, which no safe API exposes, and an unchecked store into it. Safe:
        // the span covers exactly the free capacity and ends with the closure, the group fits it (checked above),
        // and exactly its bytes are counted as initialized.
        unsafe withUnsafeMutableBytes { buffer, initializedCount in
            var free = unsafe MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: buffer[initializedCount...]))
            unsafe Store.group(group, to: &free, at: 0)
            initializedCount &+= T.byteCount
        }
    }

    /// Runs `body` with a span over the free capacity (or its first `byteCount` bytes), then appends the
    /// bytes `body` reports writing at the span's start: for code that writes through a `MutableRawSpan`, such
    /// as a decoder writing at its own offsets, or a cipher that encrypts in place and keeps fewer bytes than
    /// it was given.
    ///
    /// ```swift
    /// let consumed = try output.withFreeCapacity { span, written throws(BytesError) in
    ///     let result = try stream.run(input, into: &span, at: 0)
    ///     written = result.end
    ///     return result.consumed
    /// }
    /// ```
    ///
    /// The span's bytes start out uninitialized: write before reading. For writing fields in order,
    /// ``withBytesWriter(bitOrder:_:)`` is simpler.
    ///
    /// - Parameters:
    ///   - byteCount: The size of the span: at most ``Swift/OutputRawSpan/freeCapacity``. `nil`, the default,
    ///     for all of it.
    ///   - body: Receives the span, and the number of bytes written at its start, 0: set it to what was
    ///     written. If `body` throws, nothing is appended.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    /// - Precondition: `byteCount` fits the free capacity; `body` reports between 0 and the span's size, and
    ///   leaves the span it was given in place.
    @export(implementation) @inline(__always)
    mutating func withFreeCapacity<R: ~Copyable, E: Error>(
        byteCount: Int? = nil, _ body: (inout MutableRawSpan, _ written: inout Int) throws(E) -> R
    ) throws(E) -> R {
        let count = byteCount ?? freeCapacity
        precondition(count >= 0 && count <= freeCapacity, "Asking for more than an output span's free capacity")
        // Unsafe: a span over the free capacity, which no safe API exposes. Safe: the span covers `count` bytes
        // of it (checked above) and ends with the closure; `body` must leave that span in place (checked
        // below), and only the bytes it reports writing, within the span, are counted as initialized.
        return try unsafe withUnsafeMutableBytes { buffer, initializedCount throws(E) -> R in
            let free = unsafe UnsafeMutableRawBufferPointer(rebasing: buffer[initializedCount..<(initializedCount &+ count)])
            var span = unsafe MutableRawSpan(_unsafeBytes: free)
            var written = 0
            let result = try body(&span, &written)
            precondition(written >= 0 && written <= count, "Reporting more bytes written than an output span's free capacity")
            precondition(
                span.byteCount == count && span.withUnsafeBytes { unsafe $0.baseAddress == UnsafeRawPointer(free.baseAddress) },
                "Replacing the span over an output span's free capacity"
            )
            initializedCount &+= written
            return result
        }
    }
}

public extension MutableRawSpan {
    /// Runs `body` with an empty output span over these bytes from `offset`: what it appends overwrites them.
    /// For streaming into a buffer that already exists, such as a pipeline's output into a reused array.
    ///
    /// ```swift
    /// let produced = try bytes.withOutputRawSpan { output throws(BytesError) in
    ///     _ = try pipeline.transform(input, into: &output, flush: .flush)
    ///     return output.byteCount
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - offset: Where the output span starts, 0 through `byteCount`.
    ///   - body: Receives the output span. The bytes it appends stay written when it returns or throws.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    /// - Precondition: `offset` is within the span, and `body` leaves the output span it was given in place.
    @export(implementation)
    mutating func withOutputRawSpan<R, E: Error>(
        overwritingFrom offset: Int = 0, _ body: (inout OutputRawSpan) throws(E) -> R
    ) throws(E) -> R {
        precondition(offset >= 0 && offset <= byteCount, "An output span starting outside a span")
        // Unsafe: an output span over these bytes. Safe: it covers `offset...` (checked above) and ends with the
        // closure.
        return try withUnsafeMutableBytes { buffer throws(E) -> R in
            try unsafe UnsafeMutableRawBufferPointer(rebasing: buffer[offset...]).withOutputRawSpan(body).result
        }
    }
}

public extension MutableSpan where Element == UInt8 {
    /// Runs `body` with an empty output span over these bytes from `offset`, as
    /// ``Swift/MutableRawSpan/withOutputRawSpan(overwritingFrom:_:)`` does.
    ///
    /// - Parameters:
    ///   - offset: Where the output span starts, 0 through `count`.
    ///   - body: Receives the output span.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    @export(implementation)
    mutating func withOutputRawSpan<R, E: Error>(
        overwritingFrom offset: Int = 0, _ body: (inout OutputRawSpan) throws(E) -> R
    ) throws(E) -> R {
        var bytes = MutableRawSpan(mutating: &self)
        return try bytes.withOutputRawSpan(overwritingFrom: offset, body)
    }
}

// MARK: - Buffer pointers

public extension UnsafeMutableRawBufferPointer {
    /// Runs `body` with an output span over this memory, and says how many bytes it holds then: for a decoder that
    /// writes into a buffer its owner allocated.
    ///
    /// ```swift
    /// // Unsafe: writes the buffer. Safe: it's this reader's, and nothing else uses it meanwhile.
    /// let (count, progress) = try unsafe buffer.withOutputRawSpan { output throws(BytesError) in
    ///     try decoder.transform(input, into: &output, flush: .finish)
    /// }
    /// ```
    ///
    /// The span is finalized however `body` ends. When `body` throws, only its error arrives: the bytes it appended
    /// stay in the memory, but nothing counts them, so treat the memory past `initializedCount` as uninitialized. A
    /// caller that needs their number keeps the span's `byteCount` in `body` before it throws.
    ///
    /// Unsafe: the memory must be valid, and this call's alone, until it returns.
    ///
    /// - Parameters:
    ///   - initializedCount: How many bytes at the start are initialized already: the span starts with them, and `body`
    ///     appends after them.
    ///   - body: Receives the output span.
    /// - Returns: The initialized bytes at the memory's start, `initializedCount` included, and what `body` returns.
    /// - Throws: What `body` throws.
    /// - Precondition: `initializedCount` is 0 through `count`, and `body` leaves the output span it was given in place.
    @unsafe @export(implementation) @inline(__always)
    func withOutputRawSpan<R, E: Error>(
        initializedCount: Int = 0, _ body: (inout OutputRawSpan) throws(E) -> R
    ) throws(E) -> (count: Int, result: R) {
        precondition(initializedCount >= 0 && initializedCount <= count, "More bytes initialized than a buffer has")
        // Unsafe: an output span over this memory. Safe: the caller's for the call; `finalize` checks that `body` left
        // the span in place, on both ways out.
        var output = unsafe OutputRawSpan(buffer: self, initializedCount: initializedCount)
        let result: R
        do throws(E) {
            result = try body(&output)
        } catch {
            _ = unsafe output.finalize(for: self)
            throw error
        }
        return unsafe (output.finalize(for: self), result)
    }
}

// MARK: - Arrays

public extension [UInt8] {
    /// Creates an array with a copy of `bytes`: the byte counterpart of `String(copying:)`, for keeping
    /// what a span read from ``BytesReader`` borrows.
    ///
    /// - Parameter bytes: The bytes to copy.
    @inlinable
    init(copying bytes: RawSpan) {
        // Unsafe: the span's memory as a buffer pointer. Safe: it's only read, within the closure, by the
        // standard library's `Array` initializer (a `memcpy`). Not `init(unsafeUninitializedCapacity:)`
        // with a `memcpy`: that called an unspecialized allocator, `ContiguousArray._allocateBufferUninitialized`,
        // and copying an MQTT packet's payload took about 590 instructions more per packet.
        self = bytes.withUnsafeBytes { buffer in unsafe Array(buffer) }
    }

    /// Appends a copy of `bytes`: the appending counterpart of ``init(copying:)``.
    ///
    /// - Parameter bytes: The bytes to copy.
    @inlinable
    mutating func append(copying bytes: RawSpan) {
        // Unsafe: the span's memory as a buffer pointer. Safe: it's only read, within the closure, by the
        // standard library's bulk append (a `memcpy`). Through a `BytesWriter` instead, it measured 37
        // instructions against 13, with a trap path for an error that can't happen.
        bytes.withUnsafeBytes { buffer in unsafe append(contentsOf: buffer) }
    }

    /// Appends the low `T.byteCount` bytes of `value` in `byteOrder`: for building small headers and test
    /// data in an array, where a ``BytesWriter`` would need its capacity up front.
    ///
    /// ```swift
    /// var header: [UInt8] = []
    /// header.append(UInt32(size), as: Byte4.self, .littleEndian)
    /// header.append(length, as: Byte3.self, .bigEndian)
    /// ```
    ///
    /// The same code as `withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }`, written out.
    ///
    /// - Parameters:
    ///   - value: The integer to append.
    ///   - type: The ``ByteGroup`` type, which sets the width.
    ///   - byteOrder: The order to append the bytes in.
    /// - Precondition: `value` fits in `T.byteCount` bytes (no check for the groups whose integer is exactly
    ///   their width).
    @export(implementation) @inline(__always)
    mutating func append<T: ByteGroup>(_ value: T.Integer, as type: T.Type, _ byteOrder: ByteOrder) {
        precondition(value <= T._mask, "\(value) doesn't fit in \(T.byteCount) bytes")
        // The integer's little-endian representation is the group's bytes in memory order on any host.
        Swift.withUnsafeBytes(of: T(value, byteOrder).littleEndian.littleEndian) { buffer in
            // Unsafe: appends the closure's raw buffer. Safe: its first `T.byteCount` bytes are the local's
            // (an `Integer` holds at least that many), valid inside the closure; the array copies them before it
            // returns.
            unsafe append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[..<T.byteCount]))
        }
    }

    /// Appends `value` in `encoding`, in the fewest bytes it allows: variable-length integers in test data and small
    /// headers, as ``GenericBytesWriter/write(_:as:)`` writes them.
    ///
    /// ```swift
    /// var header: [UInt8] = []
    /// header.append(UInt64(fields.count), as: .leb128())
    /// header.append(UInt64(payload.count), as: .quic)
    /// ```
    ///
    /// - Parameters:
    ///   - value: The integer to append.
    ///   - encoding: How to store it.
    /// - Precondition: `encoding` can store `value` (``IntegerEncoding/byteCount(of:)`` isn't `nil`).
    @export(implementation)
    mutating func append<E: IntegerEncoding>(_ value: UInt64, as encoding: E) {
        guard let byteCount = encoding.byteCount(of: value) else { preconditionFailure("\(value) can't be stored in \(encoding)") }
        // Checked, not trusted: a conformer's count is what's appended and written.
        precondition(byteCount > 0, "An IntegerEncoding's byteCount(of:) must be positive")
        let start = count
        append(contentsOf: repeatElement(0, count: byteCount))
        var elements = mutableSpan
        var bytes = elements.mutableBytes
        encoding.encode(value, byteCount: byteCount, to: &bytes, at: start)
    }

    /// Runs `body` with an empty output span over the array's bytes from `offset`: what it appends overwrites
    /// them, and the array's count doesn't change. For streaming into a reused buffer.
    ///
    /// ```swift
    /// var wire = [UInt8](repeating: 0, count: 1 << 20)
    /// let progress = try wire.withOutputRawSpan { output throws(BytesError) in
    ///     try pipeline.transform(batch.span.bytes, into: &output, flush: .flush)
    /// }
    /// try await connection.write(from: wire.span.bytes.extracting(0..<progress.produced))
    /// ```
    ///
    /// Typed throws pass through: unlike `withUnsafeMutableBytes`, which rethrows `any Error`, this keeps
    /// `body`'s error type. (A `throws(E)` closure passed to the array's own method also miscompiles with
    /// Swift 6.4.2, swiftlang/swift#90291.)
    ///
    /// - Parameters:
    ///   - offset: Where the output span starts, 0 through `count`.
    ///   - body: Receives the output span.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    @export(implementation)
    mutating func withOutputRawSpan<R, E: Error>(
        overwritingFrom offset: Int = 0, _ body: (inout OutputRawSpan) throws(E) -> R
    ) throws(E) -> R {
        var span = mutableSpan
        return try span.withOutputRawSpan(overwritingFrom: offset, body)
    }

    /// Appends what `body` writes to an output span over `byteCount` bytes of new capacity: a codec's whole output
    /// into an array, with nothing zeroed or copied.
    ///
    /// ```swift
    /// var compressed: [UInt8] = []
    /// try compressed.append(writingUpTo: format.maximumCompressedSize(forByteCount: input.byteCount)) {
    ///     output throws(BytesError) in try encoder.compressAll(input, into: &output)
    /// }
    /// ```
    ///
    /// When the array lacks the room, its capacity grows geometrically (at least doubling; an empty array gets exactly
    /// `byteCount`), so appending round after round stays linear; then the standard library's specialized
    /// `append(addingCapacity:initializingWith:)` appends.
    /// (`BytesWriter`'s `append(byteCapacity:bitOrder:writing:)` is the counterpart for bit and field writers.)
    ///
    /// - Parameters:
    ///   - byteCount: The most bytes `body` may write.
    ///   - body: Receives an empty output span over the new capacity.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws; then nothing is appended (the capacity stays reserved).
    /// - Precondition: `byteCount` isn't negative, and `body` leaves the output span it was given in place.
    @export(implementation)
    mutating func append<R, E: Error>(writingUpTo byteCount: Int, _ body: (inout OutputRawSpan) throws(E) -> R) throws(E) -> R {
        precondition(byteCount >= 0, "Appending a negative number of bytes")
        // An exact reserve each round reallocated every round (256 rounds of 16 KiB: 256 reallocations).
        if capacity &- count < byteCount { reserveCapacity(Swift.max(count &+ byteCount, capacity &* 2)) }
        var result: R?
        try append(addingCapacity: byteCount) { (span: inout OutputSpan<UInt8>) throws(E) in
            // Unsafe: an output span over the array's new capacity. Safe: it covers only the uninitialized part and
            // ends with the closure, and only what `body` wrote is counted.
            try unsafe span.withUnsafeMutableBufferPointer { buffer, initializedCount throws(E) in
                let free = unsafe UnsafeMutableRawBufferPointer(rebasing: UnsafeMutableRawBufferPointer(buffer)[initializedCount...])
                let written = try unsafe free.withOutputRawSpan(body)
                result = written.result
                initializedCount &+= written.count
            }
        }
        return result!
    }
}

// MARK: - ByteBuffer

/// A buffer that fills at its end and drains from its front: a socket's received bytes waiting to be
/// parsed, a pipeline's bytes between two stages, a decoder's output waiting for room.
///
/// Fill it through an output span over the free space at the end with ``fill(_:)`` (or `receive(_:)`, in
/// `BytesAsync`, from an asynchronous source); read what's there with ``unread``, and ``consume(_:)`` what was used. A partial
/// unit at the end (a packet, a record, a code) stays unread until more arrives; before the space at the end
/// runs low, a fill moves the unread bytes to the front (``compact()``), so fills stay large without moving
/// bytes every time.
///
/// ```swift
/// var received = ByteBuffer(capacity: 256 << 10)
/// while try await received.receive({ output throws(IOError) in try await connection.read(into: &output) }) > 0 {
///     received.consume(try parser.parse(received.unread))
/// }
/// ```
///
/// Copy bytes in with ``append(copying:)``; grow it with ``reserveCapacity(_:)``.
///
/// One allocation, which moves only when ``reserveCapacity(_:)`` grows it, so a fill can suspend (a socket read)
/// with its output span in place: a fill holds the buffer `inout` for its whole call, so nothing can grow it
/// meanwhile. (No `Array`'s span can stay borrowed across a suspension point.)
///
/// On Apple's platforms, a buffer of more than 256 KB is pages of its own, which go back to the system with it: malloc there keeps
/// large blocks for later ones, so a process whose connections had large buffers once would keep their memory. A new one's pages
/// cost a fault each when they're first written: a loop that needs a large buffer again and again keeps it.
///
/// `Sendable`: it owns its memory, and being `~Copyable`, only one owner can use it.
@safe @frozen
public struct ByteBuffer: ~Copyable, @unchecked Sendable {
    /// The memory, of `_capacity` bytes; `nil` for none.
    @export(implementation) var _base: UnsafeMutableRawPointer?
    @export(implementation) var _capacity: Int
    @export(implementation) var _compactionThreshold: Int
    /// The threshold is the default, half the capacity: growing keeps it half.
    @export(implementation) var _halfThreshold: Bool
    /// The unread bytes are `_start ..< _end`.
    @export(implementation) var _start = 0
    @export(implementation) package var _end = 0
    /// The highest `_end` was before it last moved back: brought up to date there (``_noteEnd()``), so that filling costs nothing.
    @export(implementation) var _highestEnd = 0

    /// All of the memory. (Not stored: its end would be the capacity a second time, in every connection's buffers.)
    @export(implementation) @inline(__always)
    package var _storage: UnsafeMutableRawBufferPointer {
        // Unsafe: a buffer pointer from an address and a size. Safe: `BufferMemory` made the memory with that size.
        unsafe UnsafeMutableRawBufferPointer(start: _base, count: _capacity)
    }

    /// Creates an empty buffer.
    ///
    /// - Parameters:
    ///   - capacity: The buffer's size in bytes. One of 0 has no memory until ``reserveCapacity(_:)``.
    ///   - compactionThreshold: ``fill(_:)`` moves the unread bytes to the front first when fewer than this
    ///     many bytes are free at the end: by default, half the capacity (and still half after growing). Lower
    ///     means fewer moves and smaller fills.
    @inlinable
    public init(capacity: Int, compactingBelow compactionThreshold: Int? = nil) {
        precondition(capacity >= 0, "A buffer of less than nothing")
        // (One that may never be used, or not before ``reserveCapacity(_:)``, costs no allocation.)
        unsafe _base = capacity > 0 ? BufferMemory.allocate(capacity).baseAddress : nil
        _capacity = capacity
        _compactionThreshold = compactionThreshold ?? capacity &>> 1
        _halfThreshold = compactionThreshold == nil
    }

    /// The buffer's size in bytes: what it was made with, until ``reserveCapacity(_:)`` grows it.
    @inlinable
    public var capacity: Int { _capacity }

    /// For its next user (`SpareBuffers`): as ``init(capacity:compactingBelow:)`` has it.
    mutating func setCompactionThreshold(_ threshold: Int?) {
        _compactionThreshold = threshold ?? _capacity &>> 1
        _halfThreshold = threshold == nil
    }

    /// ``fill(_:)`` compacts first when fewer bytes than this are free at the end.
    @inlinable
    public var compactionThreshold: Int { _compactionThreshold }

    @inlinable
    deinit {
        // Unsafe: frees the memory. Safe: `BufferMemory` made it, and its only owner ends here.
        unsafe BufferMemory.deallocate(_storage)
    }

    /// The bytes filled but not yet consumed.
    @inlinable
    public var unread: RawSpan {
        @_lifetime(borrow self)
        get {
            // Unsafe: a span over the allocation. Safe: `_start ..< _end` is always within it and initialized,
            // and the span borrows `self`, which owns the memory.
            let span = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: _storage[_start..<_end]))
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }

    /// The number of unread bytes.
    @inlinable
    public var unreadByteCount: Int { _end &- _start }

    /// Whether no unread bytes remain.
    @inlinable
    public var isEmpty: Bool { _start == _end }

    /// Whether the unread bytes fill the buffer: no fill can add anything, even after compacting.
    @inlinable
    public var isFull: Bool { _end &- _start == capacity }

    /// The bytes free at the end: what a fill can add without compacting. Compare ``availableCapacity``.
    @inlinable
    public var freeCapacity: Int { capacity &- _end }

    /// The bytes free in all, at the end and before the unread bytes: what a fill or ``append(copying:)`` can add
    /// once the unread bytes are moved to the front. At least ``freeCapacity``.
    @inlinable
    public var availableCapacity: Int { capacity &- (_end &- _start) }

    /// How much of the capacity was ever used: the most bytes, from the memory's start, that were filled since it was allocated.
    ///
    /// Memory that nothing was written to takes no space yet (a large buffer's pages come from the system one by one), but what was
    /// written to stays taken, whatever became of the bytes: ``consume(_:)``, ``compact()``, and ``removeAll()`` don't lower this, and it
    /// goes along when a buffer is swapped, or kept in ``SpareBuffers``. It starts again with new memory only: a buffer that
    /// ``reserveCapacity(_:)`` moved has used what was copied. For budgets that count what buffers really hold.
    ///
    /// (What a fill's body wrote without reporting it isn't known here, so it isn't counted.)
    @inlinable
    public var usedCapacity: Int { Swift.max(_highestEnd, _end) }

    /// Remembers how far the buffer is filled: before `_end` moves back.
    @inlinable @inline(__always)
    mutating func _noteEnd() { _highestEnd = Swift.max(_highestEnd, _end) }

    /// Grows the buffer to at least `minimumCapacity` bytes, keeping the unread bytes (moved to the front, of a new
    /// allocation unless a large one could be made longer where it is). Nothing happens if it's already that large.
    ///
    /// Spans from ``unread`` end before this call (it's `mutating`); pointers taken from them don't stay valid.
    ///
    /// - Parameter minimumCapacity: The least capacity wanted.
    @inlinable
    public mutating func reserveCapacity(_ minimumCapacity: Int) {
        guard minimumCapacity > capacity else { return }
        defer { if _halfThreshold { _compactionThreshold = minimumCapacity &>> 1 } }
        // Unsafe: gives up the old extent for the new. Safe: it's the same memory and more, and this call holds `self` `inout`.
        if _capacity > BufferMemory.largestBlock, let longer = unsafe BufferMemory.extend(_storage, to: minimumCapacity) {
            unsafe _base = longer.baseAddress
            _capacity = minimumCapacity
            compact()
            return
        }
        let count = _end &- _start
        let bigger = unsafe BufferMemory.allocate(minimumCapacity)
        // Unsafe: copies the unread bytes between two allocations, then frees the old one. Safe: `_start ..< _end` is
        // within the old allocation and initialized, `count` bytes fit in the new one (it's larger), and nothing
        // refers to the old one past this point (spans over it borrowed `self`, which this call holds `inout`).
        // (There's no old one if its capacity was 0.)
        if let old = unsafe _base { unsafe bigger.baseAddress!.copyMemory(from: old.advanced(by: _start), byteCount: count) }
        unsafe BufferMemory.deallocate(_storage)
        unsafe _base = bigger.baseAddress
        _capacity = minimumCapacity
        _start = 0
        _end = count
        _highestEnd = 0
    }

    /// Appends a copy of `bytes`, first moving the unread bytes to the front if they don't fit at the end.
    ///
    /// - Parameter bytes: The bytes to copy.
    /// - Precondition: They fit: `bytes.byteCount` is at most ``availableCapacity``. (Cap the copy first, or grow the
    ///   buffer with ``reserveCapacity(_:)``.)
    @inlinable
    public mutating func append(copying bytes: RawSpan) {
        let count = bytes.byteCount
        precondition(count <= capacity &- (_end &- _start), "Appending more bytes than a buffer has room for")
        guard count > 0 else { return }
        if count > capacity &- _end { compact() }
        // Unsafe: copies into the free space. Safe: `count` bytes fit after `_end` (checked, after compacting), and
        // the source is the span's own memory, valid inside its closure.
        bytes.withUnsafeBytes { source in
            unsafe _base!.advanced(by: _end).copyMemory(from: source.baseAddress!, byteCount: count)
        }
        _end &+= count
    }

    /// The unread bytes, to change where they are: a protocol's rewriting of what it received (HTTP/1's folded fields, a mask).
    ///
    /// - Parameter body: Receives a mutable span over them.
    /// - Returns: What `body` returns.
    @export(implementation)
    public mutating func withMutableUnread<R: ~Copyable, E: Error>(_ body: (inout MutableRawSpan) throws(E) -> R) throws(E) -> R {
        // Unsafe: a mutable span over the unread bytes. Safe: `_start ..< _end` is within the allocation and initialized, and
        // `self` is held `inout` for the call, so nothing else sees them meanwhile.
        var span = unsafe MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: _storage[_start..<_end]))
        return try body(&span)
    }

    /// Drops the first `byteCount` unread bytes, which were used. Once none remain, the next fill starts at
    /// the front, with nothing to move.
    ///
    /// - Parameter byteCount: How many bytes to drop.
    /// - Precondition: `byteCount` is between 0 and ``unreadByteCount``.
    @inlinable
    public mutating func consume(_ byteCount: Int) {
        precondition(byteCount >= 0 && byteCount <= _end &- _start, "Consuming more than a buffer's unread bytes")
        _start &+= byteCount
        if _start == _end {
            _noteEnd()
            _start = 0
            _end = 0
        }
    }

    /// Drops every unread byte.
    @inlinable
    public mutating func removeAll() {
        _noteEnd()
        _start = 0
        _end = 0
    }

    /// Moves the unread bytes to the front, freeing everything after them.
    ///
    /// - Returns: Whether anything moved: `false` if the unread bytes were already at the front.
    @inlinable
    @discardableResult
    public mutating func compact() -> Bool {
        guard _start > 0 else { return false }
        _moveToFront()
        return true
    }

    /// The work of ``compact()``, out of line: it's rare, and inlined into every ``fill(_:)`` it kept those from being inlined themselves (the nine-byte
    /// header of an HTTP/2 frame took 100 instructions more).
    @usableFromInline @inline(never)
    mutating func _moveToFront() {
        _noteEnd()
        let count = _end &- _start
        // Unsafe: `memmove` within the allocation. Safe: both ranges are inside it, and `copyMemory` allows
        // them to overlap.
        unsafe _base!.copyMemory(from: _base!.advanced(by: _start), byteCount: count)
        _start = 0
        _end = count
    }

    /// Appends what `body` writes to an output span over the free space at the end. First compacts if less
    /// than ``compactionThreshold`` bytes are free there.
    ///
    /// ```swift
    /// let progress = try buffer.fill { output throws(BytesError) in
    ///     try decoder.transform(input, into: &output, flush: .none)
    /// }
    /// ```
    ///
    /// - Parameter body: Receives an output span over the free space, which may be empty if the buffer is
    ///   full. What it appends is added to the unread bytes, even if it throws.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    /// - Precondition: `body` leaves the output span it was given in place.
    @export(implementation)
    public mutating func fill<R: ~Copyable, E: Error>(_ body: (inout OutputRawSpan) throws(E) -> R) throws(E) -> R {
        if capacity &- _end < compactionThreshold {
            compact()
        }
        // Unsafe: an output span over the free space. Safe: it covers exactly `_end...` of the allocation and
        // ends with this call; `finalize` checks that `body` left it in place, and counts what it appended.
        let free = unsafe UnsafeMutableRawBufferPointer(rebasing: _storage[_end...])
        var output = unsafe OutputRawSpan(buffer: free, initializedCount: 0)
        let result: R
        do throws(E) {
            result = try body(&output)
        } catch {
            _end &+= unsafe output.finalize(for: free)
            throw error
        }
        _end &+= unsafe output.finalize(for: free)
        return result
    }

    /// Appends what `body` writes into a mutable span over the free space at the end, for writers that fill a
    /// `MutableRawSpan` and report a count (a read into a buffer). Compacts first as ``fill(_:)`` does.
    ///
    /// ```swift
    /// let added = buffer.withFreeCapacity { span, written in written = source.read(into: &span) }
    /// ```
    ///
    /// - Parameters:
    ///   - byteCount: How many free bytes to give `body`: all of them by default.
    ///   - body: Receives the span (its contents undefined) and sets `written` to how many of its first bytes it
    ///     wrote; those are added to the unread bytes when it returns.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws; then nothing is added.
    /// - Precondition: `byteCount` is at most the free space (after compacting); `written` is at most the span's
    ///   size, and `body` leaves the span it was given in place.
    @export(implementation) @inline(__always)
    public mutating func withFreeCapacity<R: ~Copyable, E: Error>(
        byteCount: Int? = nil, _ body: (inout MutableRawSpan, _ written: inout Int) throws(E) -> R
    ) throws(E) -> R {
        try fill { (output: inout OutputRawSpan) throws(E) -> R in try output.withFreeCapacity(byteCount: byteCount, body) }
    }
}
