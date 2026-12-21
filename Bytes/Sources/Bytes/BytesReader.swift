/// The order in which ``BytesReader`` reads the bits within each byte.
public enum BitOrder: Hashable, Sendable {
    /// The most significant bit (bit 7) first, as in most network protocols and media formats.
    case mostSignificantFirst
    /// The least significant bit (bit 0) first, as in DEFLATE.
    case leastSignificantFirst
}

/// An error from Bytes and the modules built on it: reading with a ``BytesReader``, writing with a
/// ``BytesWriter``, decoding and encoding with the codecs (malformed, truncated, or unsupported data, a failed check, too
/// little output room). A read that throws doesn't consume anything. Work that stops when its task is cancelled throws
/// ``CancellableError`` around it.
///
/// It carries no payload: it's every codec's typed-throws error, one byte wherever it's passed. Where a reader's
/// failures need a position, ``GenericBytesReader/located(_:)`` adds one (``LocatedBytesError``).
public enum BytesError: Error, Hashable, Sendable {
    /// Fewer bits remain than the read needs, or a seek went past the end. For a codec, the data is truncated: the
    /// input ended inside a stream (at `.finish`, or a whole buffer that stops short).
    case insufficientData
    /// A value disagrees with the one expected: an `expect` read another, or a size or count differs from the one the
    /// caller or the container states (a decoder's `decodedSize`, a frame's content size, an index's record of its
    /// blocks). A stored check value that fails is ``checksumMismatch``.
    case mismatch
    /// A check value stored with the data doesn't match it: a CRC, Adler-32, or content checksum (gzip, zlib, bzip2,
    /// xz, Zstandard). The data is corrupt, or was changed.
    case checksumMismatch
    /// The data is valid, but uses something this implementation doesn't do: a Zstandard dictionary, a zlib preset
    /// dictionary, an xz filter other than LZMA2, a field or flag the format reserves for future use. Or the call asks
    /// a format for something it doesn't do (streaming a format that works on whole buffers only). Corrupt data is
    /// ``invalidValue``.
    case unsupported
    /// ``GenericBytesReader/read(viewing:count:)`` was asked to view memory that isn't aligned for its element type.
    case misaligned
    /// A ``BytesWriter``, or a codec's output buffer, has less room left than the write needs: more room would let
    /// it go on.
    case insufficientCapacity
    /// A limit the caller set was reached: a decoder's most output (`maximumSize`), window (Zstandard's
    /// `maximumWindowSize`, or the 2 GiB a decoder can address), or dictionary (LZMA's and RAR's
    /// `maximumDictionarySize`), or a parallel decoder's memory budget, in `BytesCompression`. The data may be valid, but
    /// it needs more than the caller allows; unlike ``insufficientCapacity``, more room in the output wouldn't help. Output
    /// past a size the container states is ``mismatch``, never this.
    case limitExceeded
    /// A field's value isn't valid for the type it's read as: an undefined enum case, malformed UTF-8, a
    /// LEB128 integer longer than allowed, a negative seek offset, or a length too large for its prefix when
    /// writing. For a codec, the data is corrupt: something its format rules out. Also a call that isn't valid in the
    /// object's state (coding before a format is chosen) or a parameter out of range.
    case invalidValue
    /// ``GenericBytesReader/expectEnd()`` found unread bytes in a section that should have been fully consumed.
    case trailingData
}

/// A failure, or a stop because the task was cancelled: what work that can be cancelled throws, keeping its own error
/// typed. The parallel codecs' `async` entry points (`BytesCompressionAsync`) throw `CancellableError<BytesError>`.
///
/// ```swift
/// do throws(CancellableError<BytesError>) {
///     let consumed = try await decoder.decompressAll(input, into: &output, on: queue)
/// } catch .cancelled {
///     // Stopped early: the output is incomplete.
/// } catch let .failed(error) {
///     // The data, or the output's room: as the synchronous call.
/// }
/// ```
public enum CancellableError<Failure: Error>: Error {
    /// The task was cancelled and the work stopped early. The output is incomplete; what was written stays written.
    case cancelled
    /// The work failed, as it would have without cancellation.
    case failed(Failure)
}

extension CancellableError: Equatable where Failure: Equatable {}
extension CancellableError: Hashable where Failure: Hashable {}

extension CancellableError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .cancelled: "cancelled"
        case let .failed(error): "\(error)"
        }
    }
}

/// A ``BytesError`` with the byte offset of the read that threw it, from ``GenericBytesReader/located(_:)``.
public struct LocatedBytesError: Error, Hashable, Sendable {
    /// What went wrong.
    public var error: BytesError
    /// Where: the byte offset, in the cursor that made it, of the read that failed.
    public var byteOffset: Int

    /// Creates a located error.
    ///
    /// - Parameters:
    ///   - error: What went wrong.
    ///   - byteOffset: The byte offset of the read that failed.
    @inlinable
    public init(_ error: BytesError, byteOffset: Int) {
        self.error = error
        self.byteOffset = byteOffset
    }
}

/// A cursor that parses binary data from borrowed memory, field by field, at bit or byte granularity.
///
/// Read fixed-width fields as ``ByteGroup`` values (``Byte2`` through ``Byte16``) or directly as integers in
/// a `ByteOrder`, and sub-byte fields as ``Bits`` (``Bit``, ``Crumb``, ``Nibble``, ``Byte``), in any mix:
///
/// ```swift
/// var reader = BytesReader(span)
/// try reader.expect(0x50_4B_03_04 as Byte4)
/// let version = try reader.read(Byte2.self, .littleEndian) // UInt16
/// let length = try reader.read(Byte3.self, .bigEndian)     // UInt32
/// let flag = try reader.read(Bit.self)
/// let kind = try reader.read(Bits<3>.self)
/// ```
///
/// Fields are packed with no implicit padding: after a bit-level read, multi-byte reads continue mid-byte,
/// each byte made of the next 8 bits in ``GenericBytesReader/bitOrder``. Call ``GenericBytesReader/alignToByte()``
/// to skip to the next byte.
/// Byte-aligned reads take a fast path: one bounds check and one or two unaligned loads.
///
/// `BytesReader` is `~Escapable`, so it can't outlive the memory it reads, and every span it returns borrows that
/// same memory without copying. It's `~Copyable`, so a cursor position can't be duplicated by accident:
/// pass it `inout` to helper functions.
///
/// For data with no sub-byte fields, ``AlignedBytesReader`` has the same byte-level API with no bit state: see
/// ``BytesCursorMode``.
public typealias BytesReader = GenericBytesReader<BitAddressable>

/// A ``BytesReader`` for whole bytes only: the same byte-level API, with a bit offset that is the constant 0,
/// so reads carry no alignment tests and ``GenericBytesReader/remainingByteCount`` no partial-byte term (MQTT's
/// packet parsing: −1 to −3% instructions; a QOI decoder's per-pixel loop −22%).
///
/// ```swift
/// var reader = AlignedBytesReader(packet)
/// let type = try reader.read(Byte.self)
/// let topic = try reader.read(utf8PrefixedBy: Byte2.self, .bigEndian)
/// ```
///
/// Sub-byte fields within a byte still work through ``Byte``'s bit fields (`flags[Crumb.self, at: 6]`).
public typealias AlignedBytesReader = GenericBytesReader<ByteAligned>

/// The reader behind ``BytesReader`` and ``AlignedBytesReader``: see those, and ``BytesCursorMode``.
@safe
public struct GenericBytesReader<Mode: BytesCursorMode>: ~Copyable, ~Escapable {
    /// All the bytes being read, including those already consumed.
    public let span: RawSpan
    /// The order of bits within each byte: for ``Bits``, ``GenericBytesReader/read(bitCount:)``, and multi-byte reads
    /// that start mid-byte. Unused by ``AlignedBytesReader``.
    public let bitOrder: BitOrder
    @export(implementation) var _byteOffset: Int
    @export(implementation) var _bitOffsetStorage: Int

    /// Bits already consumed from the byte at `_byteOffset`: always 0 through 7, and the constant 0 for a
    /// byte-aligned reader.
    @export(implementation)
    var _bitOffset: Int {
        @inline(__always) get { Mode.addressesBits ? _bitOffsetStorage : 0 }
        @inline(__always) set { if Mode.addressesBits { _bitOffsetStorage = newValue } }
    }

    /// Creates a cursor at `byteOffset` and `bitOffset` in `span`, unchecked: callers pass a valid position.
    @export(implementation) @inline(__always)
    @_lifetime(copy span)
    init(_ span: RawSpan, byteOffset: Int, bitOffset: Int, bitOrder: BitOrder) {
        self.span = span
        self.bitOrder = bitOrder
        _byteOffset = byteOffset
        _bitOffsetStorage = Mode.addressesBits ? bitOffset : 0
    }
}

public extension GenericBytesReader where Mode == BitAddressable {
    /// Creates a cursor at the start of `span`.
    ///
    /// - Parameters:
    ///   - span: The bytes to read. The cursor borrows them.
    ///   - bitOrder: The order of bits within each byte for sub-byte reads.
    @inlinable
    @_lifetime(copy span)
    init(_ span: RawSpan, bitOrder: BitOrder = .mostSignificantFirst) {
        self.init(span, byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
    }

    /// Creates a cursor at the start of `span`.
    ///
    /// - Parameters:
    ///   - span: The bytes to read. The cursor borrows them.
    ///   - bitOrder: The order of bits within each byte for sub-byte reads.
    @inlinable
    @_lifetime(copy span)
    init(_ span: Span<UInt8>, bitOrder: BitOrder = .mostSignificantFirst) {
        self.init(span.bytes, bitOrder: bitOrder)
    }

    /// Creates a cursor at the byte at `offset` in `span`, which may be its end: a record found through an
    /// offset in the data, such as a zip archive's central directory.
    ///
    /// ```swift
    /// var header = try BytesReader(archive, atByteOffset: entry.localHeaderOffset) // a UInt64
    /// ```
    ///
    /// Any integer type: offsets usually come from the data, in its own width.
    ///
    /// - Parameters:
    ///   - span: The bytes to read. The cursor borrows them.
    ///   - offset: The byte offset to start at, 0 through `span.byteCount`.
    ///   - bitOrder: The order of bits within each byte for sub-byte reads.
    /// - Throws: ``BytesError/insufficientData`` if `offset` is past the end; ``BytesError/invalidValue`` if it's
    ///   negative or beyond `Int`, as ``seek(toByteOffset:)`` does.
    @export(implementation) @inline(__always)
    @_lifetime(copy span)
    init(_ span: RawSpan, atByteOffset offset: some BinaryInteger, bitOrder: BitOrder = .mostSignificantFirst) throws(BytesError) {
        self.init(span, bitOrder: bitOrder)
        try seek(toByteOffset: offset)
    }

    /// Creates a cursor at bit `position` in `span` (see ``bitPosition``), which may be its end: where a
    /// resumable decoder stopped.
    ///
    /// - Parameters:
    ///   - span: The bytes to read. The cursor borrows them.
    ///   - position: The bit position to start at, 0 through `8 × span.byteCount`.
    ///   - bitOrder: The order of bits within each byte for sub-byte reads.
    /// - Throws: ``BytesError/insufficientData`` if `position` is past the end; ``BytesError/invalidValue`` if
    ///   it's negative, as ``seek(toBitPosition:)`` does.
    @inlinable @inline(__always)
    @_lifetime(copy span)
    init(_ span: RawSpan, atBitPosition position: Int, bitOrder: BitOrder = .mostSignificantFirst) throws(BytesError) {
        self.init(span, bitOrder: bitOrder)
        try seek(toBitPosition: position)
    }

    /// A bit-addressable cursor at an aligned cursor's position, over the same data: to read sub-byte fields
    /// in a format that is otherwise whole bytes.
    ///
    /// - Parameters:
    ///   - reader: The byte-aligned cursor, consumed.
    ///   - bitOrder: The order of bits within each byte for sub-byte reads.
    @inlinable @inline(__always)
    @_lifetime(copy reader)
    init(_ reader: consuming AlignedBytesReader, bitOrder: BitOrder = .mostSignificantFirst) {
        self.init(reader.span, byteOffset: reader._byteOffset, bitOffset: 0, bitOrder: bitOrder)
    }
}

public extension GenericBytesReader where Mode: ByteAlignedCursorMode {
    /// Creates a cursor at the start of `span`.
    ///
    /// - Parameter span: The bytes to read. The cursor borrows them.
    @export(implementation)
    @_lifetime(copy span)
    init(_ span: RawSpan) {
        self.init(span, byteOffset: 0, bitOffset: 0, bitOrder: .mostSignificantFirst)
    }

    /// Creates a cursor at the start of `span`.
    ///
    /// - Parameter span: The bytes to read. The cursor borrows them.
    @export(implementation)
    @_lifetime(copy span)
    init(_ span: Span<UInt8>) {
        self.init(span.bytes)
    }

    /// Creates a cursor at the byte at `offset` in `span`, which may be its end, as
    /// ``GenericBytesReader/init(_:atByteOffset:bitOrder:)`` does.
    ///
    /// - Parameters:
    ///   - span: The bytes to read. The cursor borrows them.
    ///   - offset: The byte offset to start at, 0 through `span.byteCount`.
    /// - Throws: ``BytesError/insufficientData`` if `offset` is past the end; ``BytesError/invalidValue`` if it's
    ///   negative or beyond `Int`.
    @export(implementation) @inline(__always)
    @_lifetime(copy span)
    init(_ span: RawSpan, atByteOffset offset: some BinaryInteger) throws(BytesError) {
        self.init(span)
        try seek(toByteOffset: offset)
    }

    /// A byte-aligned cursor at a bit-addressable cursor's position, over the same data: for the
    /// byte-aligned part of a format after its sub-byte fields.
    ///
    /// - Parameter reader: The bit-addressable cursor, consumed. It must be at a byte boundary.
    /// - Throws: ``BytesError/misaligned`` if `reader` is partway through a byte.
    @export(implementation) @inline(__always)
    @_lifetime(copy reader)
    init(_ reader: consuming BytesReader) throws(BytesError) {
        guard reader._bitOffset == 0 else { throw .misaligned }
        self.init(reader.span, byteOffset: reader._byteOffset, bitOffset: 0, bitOrder: reader.bitOrder)
    }
}

// MARK: - Position

public extension GenericBytesReader {
    /// The offset in ``span`` of the byte the next read starts in.
    @export(implementation)
    var byteOffset: Int { _byteOffset }

    /// The number of bits already consumed from the byte at ``byteOffset``, from 0 through 7 (always 0 for an
    /// ``AlignedBytesReader``).
    @export(implementation)
    var bitOffset: Int { _bitOffset }

    /// The position of the next bit in ``span``, counted in bits: `8 × byteOffset + bitOffset`. Matches
    /// ``BitBuffer/bitPosition``, so a decoder can store either and resume with ``seek(toBitPosition:)``.
    @export(implementation)
    var bitPosition: Int { _byteOffset &<< 3 | _bitOffset }

    /// Whether the next read starts at the beginning of a byte.
    @export(implementation)
    var isByteAligned: Bool { _bitOffset == 0 }

    /// Whether every bit has been read.
    @export(implementation)
    var isAtEnd: Bool { _byteOffset == span.byteCount }

    /// The number of bits not yet read.
    @export(implementation)
    var remainingBitCount: Int { (span.byteCount &- _byteOffset) &<< 3 &- _bitOffset }

    /// The number of whole bytes not yet read. A partly read byte doesn't count.
    @export(implementation)
    var remainingByteCount: Int { span.byteCount &- _byteOffset &- (_bitOffset == 0 ? 0 : 1) }

    /// The whole bytes not yet read, borrowing the same memory. A partly read byte isn't included.
    @export(implementation)
    var remainingBytes: RawSpan {
        @_lifetime(copy self)
        get {
            // Unsafe: an unchecked sub-span. Safe: `remainingByteCount` is 0 through `span.byteCount - _byteOffset`.
            unsafe _bytes(from: span.byteCount &- remainingByteCount, byteCount: remainingByteCount)
        }
    }

    /// Moves to the start of the next byte, unless already at the start of one.
    @export(implementation)
    mutating func alignToByte() {
        if _bitOffset != 0 {
            _byteOffset &+= 1
            _bitOffset = 0
        }
    }

    /// Moves to the start of the byte at `offset` in ``span``, which may be `span.byteCount`, the end.
    ///
    /// Offsets usually come from the data itself, so a bad one throws, leaving the cursor where it was.
    ///
    /// - Parameter offset: The byte offset, 0 through `span.byteCount`: any integer type, as offsets read from the
    ///   data come (a `UInt64` from an ELF header needs no conversion).
    /// - Throws: ``BytesError/insufficientData`` if `offset` is past the end; ``BytesError/invalidValue`` if it's
    ///   negative or doesn't fit an `Int`.
    @export(implementation) @inline(__always)
    mutating func seek(toByteOffset offset: some BinaryInteger) throws(BytesError) {
        guard let offset = Int(exactly: offset), offset >= 0 else { throw .invalidValue }
        guard offset <= span.byteCount else { throw .insufficientData }
        _byteOffset = offset
        _bitOffset = 0
    }

    /// A place in the data this cursor was at: see ``position`` and ``rewind(to:)``.
    struct Position: Hashable, Sendable {
        /// The offset of the byte the next read started in.
        public let byteOffset: Int
        /// The bits already consumed from that byte, from 0 through 7.
        public let bitOffset: Int

        @export(implementation)
        init(byteOffset: Int, bitOffset: Int) {
            self.byteOffset = byteOffset
            self.bitOffset = bitOffset
        }

        /// The position in bits: `8 × byteOffset + bitOffset`.
        @export(implementation)
        public var bitPosition: Int { byteOffset &<< 3 | bitOffset }
    }

    /// Where the next read starts, to come back to with ``rewind(to:)``.
    @export(implementation)
    var position: Position { Position(byteOffset: _byteOffset, bitOffset: _bitOffset) }

    /// Moves back to a ``position`` taken from this cursor earlier: undoing reads, such as a message that
    /// turned out to be incomplete or invalid. Unlike ``seek(toByteOffset:)`` it can't fail, so it doesn't
    /// throw; it's two stores.
    ///
    /// ```swift
    /// let start = reader.position
    /// do {
    ///     return try readMessage(&reader)
    /// } catch {
    ///     reader.rewind(to: start) // All or nothing.
    ///     throw error
    /// }
    /// ```
    ///
    /// The all-or-nothing reads of ``atomically(_:)`` without its closure, at a steady cost whatever the body
    /// (see there): prefer this for long bodies, and where `atomically` can't return the result, such as a
    /// view of the data that depends on the cursor's lifetime.
    ///
    /// - Parameter position: A position from this cursor's ``position``.
    /// - Precondition: `position` is at or before the current position.
    @export(implementation) @inline(__always)
    mutating func rewind(to position: Position) {
        // Keeps the invariant `_assumeInvariant` states: a position no later than this cursor's is within its
        // span, and a `Position` only comes from a cursor, so its bit offset is 0 through 7.
        precondition(position.bitPosition <= bitPosition, "Rewinding to a position after the cursor")
        _byteOffset = position.byteOffset
        _bitOffset = position.bitOffset
    }

    /// Runs `body` on a copy of this cursor, and moves this one past what it read only if `body` succeeds:
    /// several reads that are all or nothing, as each single read is. A streaming parser can read a whole
    /// message this way; if its later fields haven't arrived, the cursor is still at its start.
    ///
    /// ```swift
    /// let message = try reader.atomically { (reader) throws(BytesError) in
    ///     let type = try reader.read(Byte.self)
    ///     let body = try reader.read(bytesPrefixedBy: Byte2.self, .bigEndian)
    ///     return (type, body.byteCount)
    /// }
    /// ```
    ///
    /// When a read throws, the cursor's ``byteOffset`` is where the failing read started (it consumed
    /// nothing), so it is also the error's location; inside `atomically`, check the copy's.
    ///
    /// For a long `body`, use ``position`` and ``rewind(to:)`` instead. A long closure literal isn't inlined,
    /// and then the copy of the cursor lives in memory: each entry of a zip central directory written out in
    /// the closure took 50% more instructions than the same reads without it (453 K against 301 K), the same
    /// body in an `@inline(__always)` function called from the closure cost nothing, and `position` and
    /// `rewind(to:)` cost 2% either way (Bytes' benchmarks, "Fields: Bytes, entries …").
    ///
    /// - Parameter body: Reads from the copy of the cursor passed to it.
    /// - Returns: What `body` returns.
    /// - Throws: Whatever `body` throws, leaving this cursor where it was.
    @export(implementation) @inline(__always)
    mutating func atomically<R: ~Copyable, E: Error>(_ body: (inout Self) throws(E) -> R) throws(E) -> R {
        var copy = Self(span, byteOffset: _byteOffset, bitOffset: _bitOffset, bitOrder: bitOrder)
        let result = try body(&copy)
        _byteOffset = copy._byteOffset
        _bitOffset = copy._bitOffset
        return result
    }

    /// Skips the next `byteCount` bytes (`8 × byteCount` bits, if not byte-aligned).
    ///
    /// - Parameter byteCount: The number of bytes to skip.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain; ``BytesError/invalidValue`` if
    ///   `byteCount` is negative (a length computed from the data). Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func skip(byteCount: Int) throws(BytesError) {
        _assumeInvariant()
        // One unsigned comparison checks both bounds: a negative count is a huge unsigned one.
        guard likely(UInt(bitPattern: byteCount) <= UInt(bitPattern: remainingByteCount)) else { throw Self._countError(byteCount) }
        _byteOffset &+= byteCount
    }

    /// States the cursor's invariant to the optimizer. With it, LLVM knows `span.byteCount - _byteOffset`
    /// can't wrap, so consecutive bounds checks fold into comparisons against constants.
    ///
    /// Deliberately not also `_byteOffset >= 0`, though it's equally true: measured, that one assumption
    /// stops loops of `read` calls from vectorizing (it's the only one that does; 14 against 113 GB/s for
    /// `Byte4`), at the cost of 11% more instructions in field-by-field parsing (263 against 291 K for the
    /// 2,000-entry zip directory; the fixed-size-record style is unchanged).
    @export(implementation) @inline(__always)
    internal func _assumeInvariant() {
        unsafe assume(_byteOffset <= span.byteCount)
        unsafe assume(_bitOffset >= 0)
        unsafe assume(_bitOffset < 8)
    }

    /// The `byteCount` bytes of ``span`` from `offset`, which the caller has proven are within it: a sub-span
    /// whose length is `byteCount` itself, so a constant length stays a constant for the reads that follow.
    ///
    /// Built from the base address, not `extracting(unchecked:)`: that one computes the length as `upper -
    /// lower`, overflow-checked, and with the `..<` operator's precondition; LLVM then lost a section's
    /// constant length and kept every field check inside it (zip directory with 46-byte sub-cursors: 277 K
    /// against 199 K instructions). The checked `extracting` kept the constant but repeated both bounds.
    @unsafe
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    internal func _bytes(from offset: Int, byteCount: Int) -> RawSpan {
        // Unsafe: a span made from a pointer, its lifetime tied to `span`'s. Safe: the caller proved
        // `0 <= offset` and `offset + byteCount <= span.byteCount`, so the bytes are inside `span`'s memory;
        // an empty `span` may have no base address, and then `byteCount` is 0.
        let base = span.withUnsafeBytes { $0.baseAddress }
        let bytes = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: base.map { unsafe $0 + offset }, count: byteCount))
        return unsafe _overrideLifetime(bytes, copying: span)
    }

    @export(implementation) @inline(__always)
    internal mutating func _advance(bitCount: Int) {
        let total = _bitOffset &+ bitCount
        _byteOffset &+= total &>> 3
        _bitOffset = total & 7
    }
}

public extension BytesReader {
    /// Moves to bit `position` in ``span`` (see ``bitPosition``), which may be the end. A bad position throws,
    /// leaving the cursor where it was.
    ///
    /// - Parameter position: The bit position, 0 through `8 × span.byteCount`.
    /// - Throws: ``BytesError/insufficientData`` if `position` is past the end; ``BytesError/invalidValue`` if it's
    ///   negative.
    @inlinable @inline(__always)
    mutating func seek(toBitPosition position: Int) throws(BytesError) {
        guard position >= 0 else { throw .invalidValue }
        guard position <= span.byteCount &<< 3 else { throw .insufficientData }
        _byteOffset = position &>> 3
        _bitOffset = position & 7
    }

    /// Skips the next `bitCount` bits.
    ///
    /// - Parameter bitCount: The number of bits to skip.
    /// - Throws: ``BytesError/insufficientData`` if fewer bits remain; ``BytesError/invalidValue`` if
    ///   `bitCount` is negative. Nothing is consumed either way.
    @inlinable @inline(__always)
    mutating func skip(bitCount: Int) throws(BytesError) {
        _assumeInvariant()
        // One unsigned compare: a negative count wraps above any remaining count (never negative).
        guard likely(UInt(bitPattern: bitCount) <= UInt(bitPattern: remainingBitCount)) else { throw Self._countError(bitCount) }
        _advance(bitCount: bitCount)
    }
}

// MARK: - Byte groups

public extension GenericBytesReader {
    /// Returns the next `T.byteCount` bytes without consuming them. Not byte-aligned, each byte is made of
    /// the next 8 bits in ``bitOrder``.
    ///
    /// - Parameter type: The byte group to read, such as `Byte4.self`. Inferred from context when omitted.
    /// - Returns: The group of bytes.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain.
    @export(implementation) @inline(__always)
    func peek<T: ByteGroup>(_ type: T.Type = T.self) throws(BytesError) -> T {
        _assumeInvariant()
        if likely(_bitOffset == 0) {
            guard likely(span.byteCount &- _byteOffset >= T.byteCount) else { throw .insufficientData }
            // Unsafe: an unchecked load. Safe: `T.byteCount` bytes remain (just checked).
            return unsafe Load.group(T.self, from: span, at: _byteOffset)
        }
        guard remainingByteCount >= T.byteCount else { throw .insufficientData }
        let bytes = BytesReader._unalignedBytes(T.byteCount, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder)
        return T(littleEndian: T.Integer(truncatingIfNeeded: bytes))
    }

    /// Reads the next `T.byteCount` bytes.
    ///
    /// - Parameter type: The byte group to read, such as `Byte4.self`. Inferred from context when omitted.
    /// - Returns: The group of bytes.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain, consuming nothing.
    @export(implementation) @inline(__always)
    mutating func read<T: ByteGroup>(_ type: T.Type = T.self) throws(BytesError) -> T {
        let value = try peek(T.self)
        _byteOffset &+= T.byteCount // Whole bytes leave the bit offset unchanged.
        return value
    }

    /// Returns the next `T.byteCount` bytes as an integer in `byteOrder`, without consuming them.
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the field.
    /// - Returns: The integer, unsigned.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain.
    @export(implementation) @inline(__always)
    func peek<T: ByteGroup>(_ type: T.Type, _ byteOrder: ByteOrder) throws(BytesError) -> T.Integer {
        try peek(T.self).integer(byteOrder)
    }

    /// Reads the next `T.byteCount` bytes as an integer in `byteOrder`.
    ///
    /// ```swift
    /// let size = try reader.read(Byte4.self, .littleEndian) // UInt32
    /// ```
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the field.
    /// - Returns: The integer, unsigned.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain, consuming nothing.
    @export(implementation) @inline(__always)
    mutating func read<T: ByteGroup>(_ type: T.Type, _ byteOrder: ByteOrder) throws(BytesError) -> T.Integer {
        try read(T.self).integer(byteOrder)
    }

    /// Consumes `expected` if it's next.
    ///
    /// - Parameter expected: The bytes that must come next.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain; ``BytesError/mismatch`` if the
    ///   next bytes differ. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect<T: ByteGroup>(_ expected: T) throws(BytesError) {
        guard try peek(T.self) == expected else { throw .mismatch }
        _byteOffset &+= T.byteCount
    }

    /// Consumes the next `T.byteCount` bytes if the bits selected by `mask` equal `expected`: a header whose
    /// version and reserved bits are fixed and whose other bits vary.
    ///
    /// ```swift
    /// try reader.expect(0x00_01 as Byte2, mask: 0x00_FF)   // any first byte, then 0x01
    /// ```
    ///
    /// - Parameters:
    ///   - expected: The bytes that must come next, where `mask` is set.
    ///   - mask: The bits to compare.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain; ``BytesError/mismatch`` if the
    ///   selected bits differ. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect<T: ByteGroup>(_ expected: T, mask: T) throws(BytesError) {
        guard try peek(T.self).matches(expected, mask: mask) else { throw .mismatch }
        _byteOffset &+= T.byteCount
    }

    /// Reads a `T` field in `byteOrder` as a two's complement signed integer, sign-extended to `I`: the signed
    /// counterpart of `read(_:as:_:)`, which reads a field's unsigned value.
    ///
    /// ```swift
    /// let seconds = try reader.read(Int32.self, asSigned: Byte4.self, .littleEndian)
    /// let sample = try reader.read(Int.self, asSigned: Byte3.self, .bigEndian)   // FF FF FE → -2
    /// ```
    ///
    /// - Parameters:
    ///   - type: The signed integer type to read, such as `Int32.self`.
    ///   - fieldType: The byte group the field is stored as, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the field.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole bytes remain, consuming nothing.
    /// - Precondition: `I` is at least as wide as the field (checked when the types are known, at no cost).
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger & SignedInteger, T: ByteGroup>(
        _ type: I.Type, asSigned fieldType: T.Type, _ byteOrder: ByteOrder
    ) throws(BytesError) -> I {
        try read(T.self).signedInteger(byteOrder, as: I.self)
    }

    /// Pairs `error` with this cursor's byte offset, which is where the read that threw it started: a read
    /// that throws consumes nothing. For parsers that report where the data went wrong:
    ///
    /// ```swift
    /// var reader = BytesReader(span)
    /// do throws(BytesError) {
    ///     while !reader.isAtEnd { try parseEntry(&reader) }
    /// } catch {
    ///     throw reader.located(error)
    /// }
    /// ```
    ///
    /// Use it in a `catch`, as here: the success path is unchanged (+1.3% instructions for a 2,000-entry
    /// zip directory, all in the catch). Don't wrap the parse in a closure that adds the location
    /// instead: the closure isn't inlined, so the cursor lives in memory (+15%).
    ///
    /// The offset is in this cursor. A read that failed inside a section (``readSection(byteCount:)-(Int)``) is
    /// reported at the section's start or end in its parent; locate it in the section to be exact.
    ///
    /// - Parameter error: The error a read threw.
    /// - Returns: `error` with the cursor's current byte offset.
    @export(implementation) @inline(__always)
    func located(_ error: BytesError) -> LocatedBytesError {
        LocatedBytesError(error, byteOffset: _byteOffset)
    }

    /// Returns the next ``Byte`` without consuming it: a whole byte, the one ``Bits`` width both kinds of
    /// cursor read (an ``AlignedBytesReader`` has no other). Bit-addressable cursors partway through a byte
    /// read the next 8 bits.
    ///
    /// - Parameter type: `Byte.self`.
    /// - Returns: The byte.
    /// - Throws: ``BytesError/insufficientData`` if no whole byte remains.
    @export(implementation) @inline(__always)
    func peek(_ type: Byte.Type) throws(BytesError) -> Byte {
        _assumeInvariant()
        if likely(_bitOffset == 0) {
            guard likely(_byteOffset < span.byteCount) else { throw .insufficientData }
            // Unsafe: an unchecked load. Safe: `_byteOffset` is below the byte count (just checked).
            return Byte(_unchecked: unsafe Load.native(UInt8.self, from: span, at: _byteOffset))
        }
        guard likely(remainingBitCount >= 8) else { throw .insufficientData }
        return Byte(_unchecked: BytesReader._bits(8, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder))
    }

    /// Reads the next ``Byte``.
    ///
    /// - Parameter type: `Byte.self`.
    /// - Returns: The byte.
    /// - Throws: ``BytesError/insufficientData`` if no whole byte remains, consuming nothing.
    @export(implementation) @inline(__always)
    mutating func read(_ type: Byte.Type) throws(BytesError) -> Byte {
        let value = try peek(Byte.self)
        _advance(bitCount: 8)
        return value
    }

    /// Consumes `expected` if it's the next byte.
    ///
    /// - Parameter expected: The byte that must come next.
    /// - Throws: ``BytesError/insufficientData`` if no whole byte remains; ``BytesError/mismatch`` if the next
    ///   byte differs. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect(_ expected: Byte) throws(BytesError) {
        guard try peek(Byte.self) == expected else { throw .mismatch }
        _advance(bitCount: 8)
    }

    /// Consumes the next byte if its bits selected by `mask` equal `expected`.
    ///
    /// - Parameters:
    ///   - expected: The bits that must come next, where `mask` is set.
    ///   - mask: The bits to compare.
    /// - Throws: ``BytesError/insufficientData`` if no whole byte remains; ``BytesError/mismatch`` if the
    ///   selected bits differ. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect(_ expected: Byte, mask: Byte) throws(BytesError) {
        guard try peek(Byte.self).matches(expected, mask: mask) else { throw .mismatch }
        _advance(bitCount: 8)
    }
}

// Out-of-line helpers, in the bit-addressable reader's own extension so that they're not generic: called from
// either mode's specialized code, they take no type metadata.
extension BytesReader {
    /// The next `count` bytes (1 through 16) when not byte-aligned, as a little-endian integer. Bounds already
    /// checked.
    ///
    /// Out of line and static, taking plain values: if it borrowed `self`, every caller would spill the
    /// whole cursor to the stack to pass its address, even on the aligned fast path.
    ///
    /// - Parameters:
    ///   - count: The number of bytes to assemble.
    ///   - span: The bytes being read.
    ///   - byteOffset: The byte the first of them starts in.
    ///   - bit: Bits already consumed from that byte, 1 through 7.
    ///   - bitOrder: The order of bits within each byte.
    /// - Returns: The bytes, the first in the low bits.
    @usableFromInline
    static func _unalignedBytes(_ count: Int, in span: RawSpan, atByte byteOffset: Int, bit: Int, bitOrder: BitOrder) -> UInt128 {
        var value: UInt128 = 0
        for index in 0..<count {
            let byte = _bits(8, in: span, atByte: byteOffset &+ index, bit: bit, bitOrder: bitOrder)
            value |= UInt128(byte) &<< (8 &* index)
        }
        return value
    }
}

// MARK: - Bits

public extension BytesReader {
    /// Returns the next `width` bits without consuming them.
    ///
    /// - Parameter type: The bit field to read, such as `Nibble.self`. Inferred from context when omitted.
    /// - Returns: The bits, as a ``Bits`` value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `width` bits remain.
    @export(implementation) @inline(__always)
    func peek<let width: Int>(_ type: Bits<width>.Type = Bits<width>.self) throws(BytesError) -> Bits<width> {
        Bits<width>._checkWidth()
        _assumeInvariant()
        if width == 8, likely(_bitOffset == 0) {
            guard likely(_byteOffset < span.byteCount) else { throw .insufficientData }
            // Unsafe: an unchecked load. Safe: `_byteOffset` is below the byte count (just checked).
            return Bits(_unchecked: unsafe Load.native(UInt8.self, from: span, at: _byteOffset))
        }
        guard likely(remainingBitCount >= width) else { throw .insufficientData }
        return Bits(_unchecked: Self._bits(width, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder))
    }

    /// Reads the next `width` bits, in ``bitOrder``.
    ///
    /// - Parameter type: The bit field to read, such as `Nibble.self`. Inferred from context when omitted.
    /// - Returns: The bits, as a ``Bits`` value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `width` bits remain, consuming nothing.
    @export(implementation) @inline(__always)
    mutating func read<let width: Int>(_ type: Bits<width>.Type = Bits<width>.self) throws(BytesError) -> Bits<width> {
        let value = try peek(Bits<width>.self)
        _advance(bitCount: width)
        return value
    }

    /// Consumes `expected` if it's next.
    ///
    /// - Parameter expected: The bits that must come next.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `width` bits remain; ``BytesError/mismatch`` if
    ///   the next bits differ. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect<let width: Int>(_ expected: Bits<width>) throws(BytesError) {
        guard try peek(Bits<width>.self) == expected else { throw .mismatch }
        _advance(bitCount: width)
    }

    /// Consumes the next `width` bits if the bits selected by `mask` equal `expected`.
    ///
    /// - Parameters:
    ///   - expected: The bits that must come next, where `mask` is set.
    ///   - mask: The bits to compare.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `width` bits remain; ``BytesError/mismatch`` if
    ///   the selected bits differ. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func expect<let width: Int>(_ expected: Bits<width>, mask: Bits<width>) throws(BytesError) {
        guard try peek(Bits<width>.self).matches(expected, mask: mask) else { throw .mismatch }
        _advance(bitCount: width)
    }

    /// Returns whether the next bit is set, without consuming it.
    ///
    /// - Parameter type: `Bool.self`, which selects this overload.
    /// - Returns: `true` if the next bit is 1.
    /// - Throws: ``BytesError/insufficientData`` if no bits remain.
    @inlinable @inline(__always)
    func peek(_ type: Bool.Type) throws(BytesError) -> Bool {
        try peek(Bit.self).isSet
    }

    /// Reads the next bit as a flag: `true` for 1.
    ///
    /// ```swift
    /// let hasTimestamp = try header.read(Bool.self)
    /// ```
    ///
    /// Several flags that fill a byte, at a byte boundary, are cheaper as one ``Byte`` taken apart with
    /// `[bit:]`: see <doc:WritingParsers#Keep-it-fast>.
    ///
    /// - Parameter type: `Bool.self`, which selects this overload.
    /// - Returns: `true` if the bit is 1.
    /// - Throws: ``BytesError/insufficientData`` if no bits remain, consuming nothing.
    @inlinable @inline(__always)
    mutating func read(_ type: Bool.Type) throws(BytesError) -> Bool {
        try read(Bit.self).isSet
    }

    /// Reads the next `bitCount` bits (1 through 64) as a two's-complement signed integer: the first bit
    /// of the field is its sign for ``BitOrder/mostSignificantFirst``, the last for
    /// ``BitOrder/leastSignificantFirst``, as ``read(bitCount:)`` assembles them.
    ///
    /// ```swift
    /// let delta = try reader.readSigned(bitCount: 12)   // -2048 through 2047
    /// ```
    ///
    /// - Parameter bitCount: The field's width in bits, 1 through 64.
    /// - Returns: The sign-extended value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `bitCount` bits remain, consuming nothing.
    /// - Precondition: `bitCount` is 1 through 64.
    @inlinable @inline(__always)
    mutating func readSigned(bitCount: Int) throws(BytesError) -> Int64 {
        precondition(bitCount >= 1 && bitCount <= 64, "Bit count must be 1 through 64")
        let raw = try read(bitCount: bitCount)
        let shift = Int64(64 &- bitCount)
        return Int64(bitPattern: raw &<< UInt64(shift)) &>> shift
    }

    /// Returns the next `bitCount` bits (0 through 64) as an integer, without consuming them.
    ///
    /// The first bit read is the most significant for ``BitOrder/mostSignificantFirst``, and the least
    /// significant for ``BitOrder/leastSignificantFirst``.
    ///
    /// - Parameter bitCount: The number of bits, 0 through 64.
    /// - Returns: The bits, right-aligned: 0 for a `bitCount` of 0.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `bitCount` bits remain.
    /// - Precondition: `bitCount` is 0 through 64.
    @inlinable @inline(__always)
    func peek(bitCount: Int) throws(BytesError) -> UInt64 {
        precondition(UInt(bitPattern: bitCount) <= 64, "Bit count must be 0 through 64") // One compare: negatives wrap.
        _assumeInvariant()
        guard likely(remainingBitCount >= bitCount) else { throw .insufficientData }
        guard bitCount > 0 else { return 0 }
        if likely(bitCount <= 57) {
            return Self._wideBits(bitCount, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder)
        }
        // Beyond 57 bits, the bits can span 9 bytes: read them as 32 bits, then the rest.
        let first = Self._wideBits(32, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder)
        let second = Self._wideBits(bitCount &- 32, in: span, atByte: _byteOffset &+ 4, bit: _bitOffset, bitOrder: bitOrder)
        return switch bitOrder {
        case .mostSignificantFirst: first &<< (bitCount &- 32) | second
        case .leastSignificantFirst: first | second &<< 32
        }
    }

    /// Reads the next `bitCount` bits (0 through 64) as an integer, as ``peek(bitCount:)`` returns them.
    ///
    /// - Parameter bitCount: The number of bits, 0 through 64.
    /// - Returns: The bits, right-aligned.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `bitCount` bits remain, consuming nothing.
    /// - Precondition: `bitCount` is 0 through 64.
    @inlinable @inline(__always)
    mutating func read(bitCount: Int) throws(BytesError) -> UInt64 {
        let value = try peek(bitCount: bitCount)
        _advance(bitCount: bitCount)
        return value
    }

    /// Returns the bits ahead of the cursor, as many as fit in 64 (at least 57, or all that remain), without
    /// consuming them. Bits past the end of the data are zero.
    ///
    /// For decoders that look further ahead than they consume, such as Huffman decoders: index a table with
    /// the window's next bits, then ``skip(bitCount:)`` the length of the code found. The next bit is bit 0 of
    /// the window for ``BitOrder/leastSignificantFirst`` and bit 63 for ``BitOrder/mostSignificantFirst``.
    ///
    /// ```swift
    /// let window = reader.peekBitWindow()            // DEFLATE: least significant bit first
    /// let entry = table[Int(window & 0x3FF)]         // a 10-bit lookup
    /// try reader.skip(bitCount: entry.codeLength)    // throws if the code runs past the end
    /// ```
    ///
    /// One unaligned 8-byte load and a shift; within 8 bytes of the end, the remaining bytes, padded.
    ///
    /// - Returns: The window, with the next bit at the position given above.
    @inlinable @inline(__always)
    func peekBitWindow() -> UInt64 {
        _assumeInvariant()
        let window: UInt64
        if likely(span.byteCount &- _byteOffset >= 8) {
            let raw = unsafe Load.native(UInt64.self, from: span, at: _byteOffset)
            window = bitOrder == .mostSignificantFirst ? UInt64(bigEndian: raw) : UInt64(littleEndian: raw)
        } else {
            window = Self._partialWindow(in: span, atByte: _byteOffset, bitOrder: bitOrder)
        }
        return bitOrder == .mostSignificantFirst ? window &<< _bitOffset : window &>> _bitOffset
    }

    /// `count` bits starting `bit` bits into the byte at `byteOffset`. Bounds already checked.
    ///
    /// - Parameters:
    ///   - count: The number of bits, 1 through 8.
    ///   - span: The bytes being read.
    ///   - byteOffset: The byte the bits start in.
    ///   - bit: Bits already consumed from that byte, 0 through 7.
    ///   - bitOrder: The order of bits within each byte.
    /// - Returns: The bits, right-aligned.
    @inlinable @inline(__always)
    internal static func _bits(_ count: Int, in span: RawSpan, atByte byteOffset: Int, bit: Int, bitOrder: BitOrder) -> UInt8 {
        // A 16-bit window covers any 8 bits at any bit offset; near the end, the last byte padded with zeros.
        let window: UInt16
        if likely(span.byteCount &- byteOffset >= 2) {
            let raw = unsafe Load.native(UInt16.self, from: span, at: byteOffset)
            window = bitOrder == .mostSignificantFirst ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)
        } else {
            let byte = UInt16(unsafe Load.native(UInt8.self, from: span, at: byteOffset))
            window = bitOrder == .mostSignificantFirst ? byte &<< 8 : byte
        }
        return switch bitOrder {
        case .mostSignificantFirst: UInt8(truncatingIfNeeded: (window &<< bit) &>> (16 &- count))
        case .leastSignificantFirst: UInt8(truncatingIfNeeded: window &>> bit) & UInt8(truncatingIfNeeded: (1 &<< count) &- 1)
        }
    }

    /// `count` bits starting `bit` bits into the byte at `byteOffset`. Bounds already checked.
    ///
    /// - Parameters:
    ///   - count: The number of bits, 1 through 57.
    ///   - span: The bytes being read.
    ///   - byteOffset: The byte the bits start in.
    ///   - bit: Bits already consumed from that byte, 0 through 7.
    ///   - bitOrder: The order of bits within each byte.
    /// - Returns: The bits, right-aligned.
    @inlinable @inline(__always)
    internal static func _wideBits(_ count: Int, in span: RawSpan, atByte byteOffset: Int, bit: Int, bitOrder: BitOrder) -> UInt64 {
        let window: UInt64
        if likely(span.byteCount &- byteOffset >= 8) {
            let raw = unsafe Load.native(UInt64.self, from: span, at: byteOffset)
            window = bitOrder == .mostSignificantFirst ? UInt64(bigEndian: raw) : UInt64(littleEndian: raw)
        } else {
            window = _partialWindow(in: span, atByte: byteOffset, bitOrder: bitOrder)
        }
        return switch bitOrder {
        case .mostSignificantFirst: (window &<< bit) &>> (64 &- count)
        case .leastSignificantFirst: (window &>> bit) & ((1 &<< count) &- 1)
        }
    }

    /// The last (fewer than 8) bytes from `byteOffset`, as a 64-bit window padded with zeros.
    ///
    /// - Parameters:
    ///   - span: The bytes being read.
    ///   - byteOffset: The first byte of the window.
    ///   - bitOrder: The order of bits within each byte: the first byte is the window's top for
    ///     ``BitOrder/mostSignificantFirst``, its bottom for ``BitOrder/leastSignificantFirst``.
    /// - Returns: The window.
    @usableFromInline
    internal static func _partialWindow(in span: RawSpan, atByte byteOffset: Int, bitOrder: BitOrder) -> UInt64 {
        var window: UInt64 = 0
        var index = 0
        for offset in byteOffset..<span.byteCount {
            let byte = UInt64(unsafe Load.native(UInt8.self, from: span, at: offset))
            let shift = bitOrder == .mostSignificantFirst ? 56 &- 8 &* index : 8 &* index
            window |= byte &<< shift
            index &+= 1
        }
        return window
    }
}

// MARK: - Spans

public extension GenericBytesReader {
    /// Reads the next `byteCount` bytes as a span borrowing the same memory.
    ///
    /// - Parameter byteCount: The number of bytes to read.
    /// - Returns: A span of the bytes.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain; ``BytesError/invalidValue`` if
    ///   `byteCount` is negative (a length computed from the data). Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    mutating func read(byteCount: Int) throws(BytesError) -> RawSpan {
        precondition(_bitOffset == 0, "Reading a span requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        // One unsigned comparison checks both bounds: a negative count is a huge unsigned one. (Two signed ones
        // cost LZ4's decoder, which reads literals by count, 2% more instructions.)
        guard likely(UInt(bitPattern: byteCount) <= UInt(bitPattern: span.byteCount &- _byteOffset)) else {
            throw Self._countError(byteCount)
        }
        // Unsafe: an unchecked sub-span. Safe: the guard proved `0 <= byteCount <= span.byteCount - _byteOffset`, with
        // the invariant `_byteOffset <= span.byteCount`. (The checked `extracting` repeated both bounds.)
        let bytes = unsafe _bytes(from: _byteOffset, byteCount: byteCount)
        _byteOffset &+= byteCount
        return bytes
    }

    /// Reads everything that remains as a span borrowing the same memory, leaving the cursor at the end: a
    /// packet's payload after its header. Never fails, so no `try`.
    ///
    /// ```swift
    /// payload = body.readRemainingBytes()
    /// ```
    ///
    /// - Returns: A span of the remaining bytes, empty at the end.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    mutating func readRemainingBytes() -> RawSpan {
        precondition(_bitOffset == 0, "Reading a span requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let start = _byteOffset
        _byteOffset = span.byteCount
        // Unsafe: an unchecked sub-span. Safe: `start` is within the span (the invariant).
        return unsafe _bytes(from: start, byteCount: span.byteCount &- start)
    }
}

// MARK: - Bulk operations

public extension GenericBytesReader {
    /// Reads consecutive `T` groups as integers in `byteOrder` until `output` is full.
    ///
    /// For example, to decode a table of big-endian 32-bit offsets:
    ///
    /// ```swift
    /// let offsets = try [UInt32](capacity: count) { output in
    ///     try reader.read(Byte4.self, .bigEndian, into: &output)
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the fields.
    ///   - output: Receives the values, filling its free capacity.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole `T`s remain than `output` has room for,
    ///   consuming nothing and appending nothing.
    @export(implementation) @inline(__always)
    mutating func read<T: ByteGroup>(
        _ type: T.Type,
        _ byteOrder: ByteOrder,
        into output: inout OutputSpan<T.Integer>
    ) throws(BytesError) {
        _assumeInvariant()
        let count = output.freeCapacity
        guard likely(remainingByteCount / T.byteCount >= count) else { throw .insufficientData }
        // An empty output may have no memory behind it: nothing to read, nothing to unwrap.
        guard count > 0 else { return }
        guard likely(_bitOffset == 0) else {
            for _ in 0..<count {
                try output.append(read(T.self, byteOrder))
            }
            return
        }
        let span = span
        let start = _byteOffset
        // Unsafe: initializes the output's free capacity through a pointer. Safe: exactly `count` values,
        // the free capacity, are initialized and counted. `OutputSpan.append` is the safe form, but its
        // per-value capacity check and count update keep the loop from vectorizing.
        unsafe output.withUnsafeMutableBufferPointer { buffer, initializedCount in
            let destination = unsafe buffer.baseAddress! + initializedCount
            var unpacked = 0
            // Odd widths: unpacked straight into the output's lanes (each value's integer type is exactly
            // one lane) with shuffles, 16 bytes at a time, or with table lookups, 64 bytes per step. The
            // loops below finish the rest.
            if GroupShuffle.isPreferred, GroupShuffle.handles(T.self) {
                let raw = UnsafeMutableRawPointer(destination)
                unpacked = switch byteOrder {
                case .littleEndian: unsafe GroupShuffle.unpack(T.self, bigEndian: false, count: count, from: span, at: start, to: raw)
                case .bigEndian: unsafe GroupShuffle.unpack(T.self, bigEndian: true, count: count, from: span, at: start, to: raw)
                }
            }
            #if NEONShuffle
            if !GroupShuffle.isPreferred, Shuffle.handles(T.self) {
                let steps = Shuffle.unpackableSteps(T.self, count: count, availableBytes: span.byteCount &- start)
                let indices = Shuffle.unpackIndices(T.self, bigEndian: byteOrder == .bigEndian)
                let raw = UnsafeMutableRawPointer(destination)
                for step in 0..<steps {
                    let lanes = unsafe Shuffle.unpack(T.self, step: step, from: span, at: start, indices)
                    unsafe raw.storeBytes(of: lanes.0, toByteOffset: step &* 64, as: SIMD16<UInt8>.self)
                    unsafe raw.storeBytes(of: lanes.1, toByteOffset: step &* 64 &+ 16, as: SIMD16<UInt8>.self)
                    unsafe raw.storeBytes(of: lanes.2, toByteOffset: step &* 64 &+ 32, as: SIMD16<UInt8>.self)
                    unsafe raw.storeBytes(of: lanes.3, toByteOffset: step &* 64 &+ 48, as: SIMD16<UInt8>.self)
                }
                unpacked = steps &* Shuffle.valuesPerStep(T.byteCount)
            }
            #endif
            // One loop per byte order, so each is a straight-line load/swap/store the compiler can vectorize.
            switch byteOrder {
            case .littleEndian:
                for index in unpacked..<count {
                    let group = unsafe Load.streamingGroup(T.self, from: span, at: start &+ index &* T.byteCount)
                    unsafe (destination + index).initialize(to: group.littleEndian)
                }
            case .bigEndian:
                for index in unpacked..<count {
                    let group = unsafe Load.streamingGroup(T.self, from: span, at: start &+ index &* T.byteCount)
                    unsafe (destination + index).initialize(to: group.bigEndian)
                }
            }
            initializedCount &+= count
        }
        _byteOffset &+= count &* T.byteCount
    }

    /// Reads `count` consecutive `T` groups as integers in `byteOrder`, into a new array: a table of offsets
    /// or sizes whose count the data gives.
    ///
    /// ```swift
    /// let offsets = try reader.read(Byte4.self, .bigEndian, count: entryCount)   // [UInt32]
    /// ```
    ///
    /// The count is checked against the bytes left before anything is allocated, so a hostile count throws
    /// rather than reserving memory for it; the values are then written in place, as
    /// ``read(_:_:into:)`` does (vectorized, and for odd widths unpacked with shuffles).
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the fields.
    ///   - count: The number of values.
    /// - Returns: The values, in order.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `count` whole `T`s remain;
    ///   ``BytesError/invalidValue`` if `count` is negative. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    mutating func read<T: ByteGroup>(_ type: T.Type, _ byteOrder: ByteOrder, count: Int) throws(BytesError) -> [T.Integer] {
        guard count >= 0 else { throw .invalidValue }
        guard likely(remainingByteCount / T.byteCount >= count) else { throw .insufficientData }
        // Filled through `append(addingCapacity:)`, which reserves exactly `count` from empty, specialized. (A
        // `reserveCapacity` first cost 20% more for 8 values; `Array(capacity:initializingWith:)` allocates
        // through the standard library's unspecialized `_allocateBufferUninitialized`.)
        var values: [T.Integer] = []
        try values.append(addingCapacity: count) { (output: inout OutputSpan<T.Integer>) throws(BytesError) in
            try read(T.self, byteOrder, into: &output)
        }
        return values
    }

    /// Reads consecutive `T` groups as two's-complement signed integers in `byteOrder`, each sign-extended to `I`,
    /// until `output` is full: 24-bit audio samples, 48-bit timestamps. For a group as wide as `I`, read the
    /// unsigned values and convert their bit patterns instead (`Int32(bitPattern:)`).
    ///
    /// - Parameters:
    ///   - type: The signed integer type of the values, such as `Int32.self`.
    ///   - fieldType: The byte group each value is stored as, such as `Byte3.self`.
    ///   - byteOrder: The byte order of the fields.
    ///   - output: Receives the values, filling its free capacity.
    /// - Throws: ``BytesError/insufficientData`` if fewer whole `T`s remain than `output` has room for,
    ///   consuming nothing and appending nothing.
    /// - Precondition: `I` is at least as wide as the group (checked when the types are known, at no cost).
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger & SignedInteger, T: ByteGroup>(
        _ type: I.Type, asSigned fieldType: T.Type, _ byteOrder: ByteOrder, into output: inout OutputSpan<I>
    ) throws(BytesError) {
        precondition(I.bitWidth >= 8 &* T.byteCount, "\(I.self) is narrower than \(T.self)")
        _assumeInvariant()
        let count = output.freeCapacity
        guard likely(remainingByteCount / T.byteCount >= count) else { throw .insufficientData }
        // An empty output may have no memory behind it: nothing to read, nothing to unwrap.
        guard count > 0 else { return }
        guard likely(_bitOffset == 0) else {
            for _ in 0..<count {
                try output.append(read(I.self, asSigned: T.self, byteOrder))
            }
            return
        }
        let span = span
        let start = _byteOffset
        // The group's bits at the top of each value, then an arithmetic shift back down copies the sign bit.
        let shift = I.bitWidth &- 8 &* T.byteCount
        // Unsafe: initializes the output's free capacity through a pointer. Safe: exactly `count` values, the free
        // capacity, are initialized and counted (as the unsigned read does, for the same reason).
        unsafe output.withUnsafeMutableBufferPointer { buffer, initializedCount in
            let destination = unsafe buffer.baseAddress! + initializedCount
            var unpacked = 0
            // Values as wide as the unsigned read's lanes: unpacked by its shuffles, then sign-extended in place.
            if GroupShuffle.isPreferred, GroupShuffle.handles(T.self), I.bitWidth == T.Integer.bitWidth {
                let raw = UnsafeMutableRawPointer(destination)
                unpacked = switch byteOrder {
                case .littleEndian: unsafe GroupShuffle.unpack(T.self, bigEndian: false, count: count, from: span, at: start, to: raw)
                case .bigEndian: unsafe GroupShuffle.unpack(T.self, bigEndian: true, count: count, from: span, at: start, to: raw)
                }
                for index in 0..<unpacked {
                    unsafe destination[index] = (destination[index] &<< shift) &>> shift
                }
            }
            switch byteOrder {
            case .littleEndian:
                for index in unpacked..<count {
                    let group = unsafe Load.streamingGroup(T.self, from: span, at: start &+ index &* T.byteCount)
                    unsafe (destination + index).initialize(to: (I(truncatingIfNeeded: group.littleEndian) &<< shift) &>> shift)
                }
            case .bigEndian:
                for index in unpacked..<count {
                    let group = unsafe Load.streamingGroup(T.self, from: span, at: start &+ index &* T.byteCount)
                    unsafe (destination + index).initialize(to: (I(truncatingIfNeeded: group.bigEndian) &<< shift) &>> shift)
                }
            }
            initializedCount &+= count
        }
        _byteOffset &+= count &* T.byteCount
    }

    /// Reads `count` consecutive `T` groups as two's-complement signed integers in `byteOrder`, each sign-extended
    /// to `I`, into a new array.
    ///
    /// ```swift
    /// let samples = try reader.read(Int32.self, asSigned: Byte3.self, .bigEndian, count: frameCount)   // 24-bit PCM
    /// ```
    ///
    /// The count is checked against the bytes left before anything is allocated; the values are written in place,
    /// as ``read(_:asSigned:_:into:)`` does.
    ///
    /// - Parameters:
    ///   - type: The signed integer type of the values, such as `Int32.self`.
    ///   - fieldType: The byte group each value is stored as, such as `Byte3.self`.
    ///   - byteOrder: The byte order of the fields.
    ///   - count: The number of values.
    /// - Returns: The values, in order.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `count` whole `T`s remain;
    ///   ``BytesError/invalidValue`` if `count` is negative. Nothing is consumed either way.
    /// - Precondition: `I` is at least as wide as the group.
    @export(implementation) @inline(__always)
    mutating func read<I: FixedWidthInteger & SignedInteger, T: ByteGroup>(
        _ type: I.Type, asSigned fieldType: T.Type, _ byteOrder: ByteOrder, count: Int
    ) throws(BytesError) -> [I] {
        guard count >= 0 else { throw .invalidValue }
        guard likely(remainingByteCount / T.byteCount >= count) else { throw .insufficientData }
        var values: [I] = []
        try values.append(addingCapacity: count) { (output: inout OutputSpan<I>) throws(BytesError) in
            try read(I.self, asSigned: T.self, byteOrder, into: &output)
        }
        return values
    }

    /// Reads `count` elements with `element`, into a new array: a table of records or variable-length entries
    /// whose count the data gives.
    ///
    /// ```swift
    /// let sections = try reader.readArray(count: header.sectionCount, minimumElementByteCount: SectionHeader.byteCount) {
    ///     reader throws(BytesError) in try reader.read(SectionHeader.self)
    /// }
    /// ```
    ///
    /// Faster than appending in a loop for long tables (256 elements or more): each element is written in place,
    /// so the array's count isn't stored and reloaded every element (a counted `append` loop around a throwing
    /// read runs at the store-to-load round trip, about 7 cycles per element). Shorter ones are appended. The
    /// element closure is called from both paths, so it isn't inlined: for a short table whose elements are cheap
    /// (an ELF file's 56 section headers), `reserveCapacity` and an `append` loop written out is about 10% faster.
    ///
    /// The count is checked against the bytes left before anything is allocated: `count` elements of at least
    /// `minimumElementByteCount` bytes each must fit, or the input is truncated. So a hostile count can't make
    /// it reserve more than `remainingByteCount / minimumElementByteCount` elements; pass the elements' encoded
    /// size (or their smallest one) to keep that close to the input's size.
    ///
    /// - Parameters:
    ///   - count: The number of elements.
    ///   - minimumElementByteCount: The fewest bytes any element is encoded in, 1 or more.
    ///   - element: Reads one element from the cursor, called `count` times in order.
    /// - Returns: The elements, in order.
    /// - Throws: ``BytesError/invalidValue`` if `count` is negative; ``BytesError/insufficientData`` if fewer
    ///   than `count × minimumElementByteCount` bytes remain; whatever `element` throws. Nothing is consumed
    ///   either way.
    /// - Precondition: `minimumElementByteCount` is at least 1.
    @export(implementation) @inline(__always)
    mutating func readArray<Element>(
        count: Int, minimumElementByteCount: Int, _ element: (inout Self) throws(BytesError) -> Element
    ) throws(BytesError) -> [Element] {
        precondition(minimumElementByteCount >= 1, "An element is at least one byte")
        guard count > 0 else {
            guard count == 0 else { throw .invalidValue }
            return []
        }
        guard likely(remainingByteCount / minimumElementByteCount >= count) else { throw .insufficientData }
        let start = position, span = span, bitOrder = bitOrder
        do throws(BytesError) {
            // Short tables: reserved and appended. `Array(capacity:initializingWith:)` allocates through the
            // standard library's unspecialized `_allocateBufferUninitialized`, which cost more per array than the
            // appends' count reloads save on a short one (ELF's 56 section headers: 1.2 against 1.0 µs).
            guard count >= 256 else {
                var elements: [Element] = []
                elements.reserveCapacity(count)
                for _ in 0..<count {
                    try elements.append(element(&self))
                }
                return elements
            }
            // Long ones: written in place through `Array(capacity:initializingWith:)`, whose closure inlines.
            // (Inside `append(addingCapacity:)`, which isn't inlined, `element` became an indirect call.)
            return try [Element](capacity: count) { (output: inout OutputSpan<Element>) throws(BytesError) in
                // Unsafe: initializes the output's free capacity (exactly `count` elements) through a pointer.
                // Safe: `initialized` grows by the number of elements written, on success and on a throw.
                try unsafe output.withUnsafeMutableBufferPointer { buffer, initialized throws(BytesError) in
                    var done = 0
                    do throws(BytesError) {
                        while done < count {
                            unsafe try buffer.initializeElement(at: done, to: element(&self))
                            done &+= 1
                        }
                    } catch {
                        initialized &+= done
                        throw error
                    }
                    initialized &+= done
                }
            }
        } catch {
            _restore(span, bitOrder: bitOrder, at: start) // `element` may have replaced the cursor.
            throw error
        }
    }

    /// Reads every remaining whole `T`, in order, calling `body` with each.
    ///
    /// When byte-aligned, this is a counted loop of unchecked loads at fixed strides, with one bounds
    /// check up front, so the compiler can vectorize it together with `body`:
    ///
    /// ```swift
    /// var sum: UInt64 = 0
    /// reader.forEach(Byte4.self) { sum &+= UInt64($0.bigEndian) }
    /// ```
    ///
    /// Unlike `for`-`in` over the cursor (which never moves it), this consumes what it reads, like any
    /// `read`. Trailing bytes too few for a whole `T` are left unread. If `body` throws, the value it threw
    /// on and everything before it are consumed.
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - body: Called with each value, in order.
    /// - Throws: Whatever `body` throws.
    // Always inlined: if the optimizer outlines a loop that calls a closure, the closure's captured
    // variables live in memory (stored every iteration) and the loop can't vectorize. That happened to
    // `Byte16`, the largest body, under the default heuristics.
    @export(implementation) @inline(__always)
    mutating func forEach<T: ByteGroup, E: Error>(_ type: T.Type, _ body: (T) throws(E) -> Void) throws(E) {
        try _forEach(T.self, limit: .max, body)
    }

    /// Reads every remaining whole `T` as an integer in `byteOrder`, in order, calling `body` with each: the
    /// loop counterpart of ``read(_:_:)->T.Integer``.
    ///
    /// ```swift
    /// var sum: UInt64 = 0
    /// reader.forEach(Byte4.self, .bigEndian) { sum &+= UInt64($0) }
    /// ```
    ///
    /// Exactly as fast as `forEach(_:_:)` with the conversion in `body`, which is what it is.
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the fields.
    ///   - body: Called with each value, in order.
    /// - Throws: Whatever `body` throws; the value it threw on and everything before it are consumed.
    @export(implementation) @inline(__always)
    mutating func forEach<T: ByteGroup, E: Error>(
        _ type: T.Type, _ byteOrder: ByteOrder, _ body: (T.Integer) throws(E) -> Void
    ) throws(E) {
        try _forEach(T.self, limit: .max) { (group: T) throws(E) in try body(group.integer(byteOrder)) }
    }

    /// `forEach(_:_:)`, reading at most `limit` values.
    ///
    /// - Parameters:
    ///   - limit: The most values to read.
    ///   - staged: Whether shuffled values go through a buffer before `body` sees them, so `body` can
    ///     vectorize. False when `body` itself only stores each value in a buffer, as iterators' do.
    ///   - body: Called with each value, in order.
    /// - Throws: Whatever `body` throws.
    @export(implementation) @inline(__always)
    internal mutating func _forEach<T: ByteGroup, E: Error>(
        _: T.Type, limit: Int, staged: Bool = true, _ body: (T) throws(E) -> Void
    ) throws(E) {
        _assumeInvariant()
        // `limit` is 0 or more (callers clamp it): a negative one would move the cursor backwards, before the span.
        // (Clamping here cost `for`-`in` over odd widths 9% more instructions.)
        let count = Swift.min(limit, remainingByteCount / T.byteCount)
        guard likely(_bitOffset == 0) else {
            for _ in 0..<count {
                let bytes = BytesReader._unalignedBytes(T.byteCount, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder)
                _byteOffset &+= T.byteCount
                try body(T(littleEndian: T.Integer(truncatingIfNeeded: bytes)))
            }
            return
        }
        let span = span
        let start = _byteOffset
        var index = 0
        do throws(E) {
            // Odd widths: values unpacked a vector (or a step of table lookups) at a time, then `body` for
            // each. 3 bytes only for iterators: with a body of its own, the plain loop below vectorizes with
            // it (`ld3`).
            if GroupShuffle.isPreferredForIteration(staged: staged), staged ? GroupShuffle.handlesIteration(T.self) : GroupShuffle.handles(T.self) {
                let vectors = GroupShuffle.unpackableVectors(T.self, count: count, availableBytes: span.byteCount &- start)
                if !staged {
                    for vector in 0..<vectors {
                        let lanes = unsafe GroupShuffle.unpack(T.self, bigEndian: false, vector: vector, from: span, at: start)
                        for slot in 0..<GroupShuffle.valuesPerVector(T.byteCount) {
                            try body(T(littleEndian: GroupShuffle.lane(T.self, lanes, slot)))
                            index &+= 1
                        }
                    }
                } else if GroupShuffle.stages(T.self, count: count) {
                    // Unpacked a chunk at a time into a stack buffer, then `body` over the chunk: a plain loop
                    // over contiguous values, which vectorizes together with `body` (taking each value from
                    // the vector instead kept `body` scalar: 2x slower summing). Shorter runs take the plain
                    // loop below. The buffer is zeroed once, then rewritten per chunk through a span (checked).
                    let chunk = GroupShuffle.chunkVectors
                    let perVector = GroupShuffle.valuesPerVector(T.byteCount)
                    try withTemporaryAllocation(of: T.Integer.self, capacity: chunk &* perVector) { storage throws(E) in
                        storage.append(repeating: 0, count: chunk &* perVector)
                        var buffer = storage.mutableSpan
                        var done = 0
                        while done < vectors {
                            let unpacked = Swift.min(chunk, vectors &- done)
                            // Unsafe: raw bytes into typed values. Safe: every bit pattern is an integer.
                            var lanes = unsafe buffer.mutableBytes
                            for vector in 0..<unpacked {
                                let values = unsafe GroupShuffle.unpack(T.self, bigEndian: false, vector: done &+ vector, from: span, at: start)
                                lanes.storeBytes(of: values, toByteOffset: vector &* 16, as: SIMD16<UInt8>.self)
                            }
                            for slot in 0..<(unpacked &* perVector) {
                                try body(T(littleEndian: buffer[slot]))
                                index &+= 1
                            }
                            done &+= unpacked
                        }
                    }
                }
            }
            #if NEONShuffle
            if !GroupShuffle.isPreferredForIteration(staged: staged), Shuffle.handlesIteration(T.self) {
                let perStep = Shuffle.valuesPerStep(T.byteCount)
                let steps = Shuffle.unpackableSteps(T.self, count: count, availableBytes: span.byteCount &- start)
                let indices = Shuffle.unpackIndices(T.self, bigEndian: false)
                for step in 0..<steps {
                    let lanes = unsafe Shuffle.unpack(T.self, step: step, from: span, at: start, indices)
                    for slot in 0..<perStep {
                        try body(T(littleEndian: Shuffle.lane(T.self, lanes, slot)))
                        index &+= 1
                    }
                }
            }
            #endif
            while index < count {
                try body(unsafe Load.streamingGroup(T.self, from: span, at: start &+ index &* T.byteCount))
                index &+= 1
            }
        } catch {
            _byteOffset = start &+ (index &+ 1) &* T.byteCount
            throw error
        }
        _byteOffset = start &+ count &* T.byteCount
    }
}

public extension BytesReader {
    /// Reads every remaining whole `Bits<width>` value, in ``bitOrder``, calling `body` with each.
    ///
    /// When byte-aligned, this loads whole blocks that hold a fixed number of values and extracts them with
    /// constant shifts: a counted loop the compiler vectorizes together with `body`. Blocks are as narrow as
    /// possible, since narrower lanes mean more values per vector instruction: one byte when `width`
    /// divides 8, three bytes (as 32 bits, loaded bytewise so it becomes NEON `ld3`) for 3-bit values, and
    /// `width` bytes (8 values, as 64 bits) otherwise. Starting mid-byte, it reads single values until it
    /// reaches a byte boundary (if the width ever lands on one), then switches to blocks.
    ///
    /// Unlike `for`-`in` over the cursor (which never moves it), this consumes what it reads, like any
    /// `read`. Trailing bits too few for a whole value are left unread. If `body` throws, the value it threw
    /// on and everything before it are consumed.
    ///
    /// - Parameters:
    ///   - type: The bit field to read, such as `Nibble.self`.
    ///   - body: Called with each value, in order.
    /// - Throws: Whatever `body` throws.
    @export(implementation) @inline(__always)
    mutating func forEach<let width: Int, E: Error>(
        _ type: Bits<width>.Type,
        _ body: (Bits<width>) throws(E) -> Void
    ) throws(E) {
        try _forEach(Bits<width>.self, limit: .max, body)
    }

    /// ``forEach(_:_:)-(Bits<width>.Type,_)``, reading at most `limit` values. A `limit` that's a multiple
    /// of 8 keeps the cursor byte-aligned for the next call.
    ///
    /// - Parameters:
    ///   - limit: The most values to read.
    ///   - body: Called with each value, in order.
    /// - Throws: Whatever `body` throws.
    @export(implementation) @inline(__always)
    internal mutating func _forEach<let width: Int, E: Error>(
        _: Bits<width>.Type,
        limit: Int,
        _ body: (Bits<width>) throws(E) -> Void
    ) throws(E) {
        Bits<width>._checkWidth()
        _assumeInvariant()
        var remaining = limit // 0 or more: callers clamp it (see above).
        // Mid-byte: single values until a byte boundary. Whether one is reachable depends on the width and
        // the bit offset (it always is for odd widths, within 7 values), so give up after 8. Whole bytes
        // never realign, so for them the loop is compiled out (its mere presence slowed `for`-`in` over
        // `Byte` values by 30%).
        var aligning = 0
        while width != 8, _bitOffset != 0, aligning < 8, remaining > 0, remainingBitCount >= width {
            let bits = Self._bits(width, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder)
            _advance(bitCount: width)
            remaining &-= 1
            aligning &+= 1
            try body(Bits(_unchecked: bits))
        }
        if likely(_bitOffset == 0) {
            let span = span
            if 8 % width == 0 {
                try _forEachBlock(UInt8.self, byteCount: 1, valueCount: 8 / width, limit: &remaining, body) { offset in
                    let byte = unsafe Load.native(UInt8.self, from: span, at: offset)
                    return (byte, byte)
                }
            } else if width == 3 {
                try _forEachBlock(UInt32.self, byteCount: 3, valueCount: 8, limit: &remaining, body) { offset in
                    let first = unsafe UInt32(Load.native(UInt8.self, from: span, at: offset))
                    let second = unsafe UInt32(Load.native(UInt8.self, from: span, at: offset &+ 1))
                    let third = unsafe UInt32(Load.native(UInt8.self, from: span, at: offset &+ 2))
                    return (first &<< 16 | second &<< 8 | third, first | second &<< 8 | third &<< 16)
                }
            } else {
                try _forEachBlock(UInt64.self, byteCount: width, valueCount: 8, limit: &remaining, body) { offset in
                    let littleEndian = unsafe Load.block(width, from: span, at: offset)
                    return (littleEndian.byteSwapped &>> (64 &- 8 &* width), littleEndian)
                }
            }
        }
        // Less than a block left (or under the limit), or not byte-aligned: one at a time.
        while remaining > 0, remainingBitCount >= width {
            let bits = Self._bits(width, in: span, atByte: _byteOffset, bit: _bitOffset, bitOrder: bitOrder)
            _advance(bitCount: width)
            remaining &-= 1
            try body(Bits(_unchecked: bits))
        }
    }

    /// Calls `body` with each value in each whole block of `byteCount` bytes from the current (byte-aligned)
    /// offset, for as many whole blocks as `limit` values allow, and subtracts the values read from `limit`.
    ///
    /// - Parameters:
    ///   - byteCount: The bytes in a block.
    ///   - valueCount: The values of `width` bits in a block.
    ///   - limit: The most values to read, reduced by the number read.
    ///   - body: Called with each value, in order.
    ///   - load: Given a block's byte offset, returns its bits interpreted big-endian and little-endian,
    ///     right-aligned.
    /// - Throws: Whatever `body` throws.
    @export(implementation) @inline(__always)
    internal mutating func _forEachBlock<let width: Int, Block: FixedWidthInteger & UnsignedInteger, E: Error>(
        _: Block.Type,
        byteCount: Int,
        valueCount: Int,
        limit: inout Int,
        _ body: (Bits<width>) throws(E) -> Void,
        load: (Int) -> (bigEndian: Block, littleEndian: Block)
    ) throws(E) {
        let blocks = Swift.min((span.byteCount &- _byteOffset) / byteCount, limit / valueCount)
        limit &-= blocks &* valueCount
        let start = _byteOffset
        let mask = Block(Bits<width>.mask)
        let blockBits = 8 &* byteCount
        var block = 0
        var value = 0
        do throws(E) {
            switch bitOrder {
            case .mostSignificantFirst:
                while block < blocks {
                    let bits = load(start &+ block &* byteCount).bigEndian
                    value = 0
                    while value < valueCount {
                        let shift = blockBits &- width &* (value &+ 1)
                        try body(Bits(_unchecked: UInt8(truncatingIfNeeded: bits &>> shift & mask)))
                        value &+= 1
                    }
                    block &+= 1
                }
            case .leastSignificantFirst:
                while block < blocks {
                    let bits = load(start &+ block &* byteCount).littleEndian
                    value = 0
                    while value < valueCount {
                        try body(Bits(_unchecked: UInt8(truncatingIfNeeded: bits &>> (width &* value) & mask)))
                        value &+= 1
                    }
                    block &+= 1
                }
            }
        } catch {
            _byteOffset = start &+ block &* byteCount
            _advance(bitCount: (value &+ 1) &* width)
            throw error
        }
        _byteOffset = start &+ blocks &* byteCount
    }
}

public extension GenericBytesReader {
    /// The offset in ``span`` of the first occurrence of `pattern` in ``remainingBytes``, or `nil`.
    ///
    /// Scans 16 positions at a time with SIMD, comparing the pattern's first and last bytes; in a block where
    /// any position matches both, compares every byte of the pattern at all 16 positions at once.
    ///
    /// - Parameter pattern: The bytes to find.
    /// - Returns: The offset of the first match, or `nil` if there is none. The cursor doesn't move.
    @export(implementation)
    func firstByteOffset<T: ByteGroup>(of pattern: T) -> Int? {
        _assumeInvariant()
        let last = span.byteCount &- T.byteCount // The last offset the pattern fits at.
        var offset = span.byteCount &- remainingByteCount
        let head = SIMD16<UInt8>(repeating: pattern[0])
        let tail = SIMD16<UInt8>(repeating: pattern[T.byteCount &- 1])
        // Each block tests 16 starting offsets, reading through `offset + 15 + byteCount - 1`.
        while offset &+ 15 <= last {
            let candidates = unsafe Load.candidates(in: span, at: offset, byteCount: T.byteCount, head: head, tail: tail)
            if unlikely(any(candidates)) {
                // Every byte of the pattern compared at all 16 offsets at once, so the first set lane is the first
                // match: a fixed cost a block with candidates, however many. (Testing the candidates a lane at a time
                // was about 100 instructions a block; walking them as a mask, 9 a candidate in a serial chain, which
                // ran twice as long as the lane tests when every offset was a candidate.)
                let lanes = ByteMatches(unsafe Load.matches(of: pattern, in: span, at: offset)).nibbleMask
                if lanes != 0 { return offset &+ lanes.trailingZeroBitCount &>> 2 }
            }
            offset &+= 16
        }
        while offset <= last {
            if unsafe Load.group(T.self, from: span, at: offset) == pattern { return offset }
            offset &+= 1
        }
        return nil
    }

    /// The offset in ``span`` of the last occurrence of `pattern` in ``remainingBytes``, or `nil`.
    ///
    /// Scans backwards 16 positions at a time, like ``firstByteOffset(of:)``.
    ///
    /// - Parameter pattern: The bytes to find.
    /// - Returns: The offset of the last match, or `nil` if there is none. The cursor doesn't move.
    @export(implementation)
    func lastByteOffset<T: ByteGroup>(of pattern: T) -> Int? {
        _assumeInvariant()
        let first = span.byteCount &- remainingByteCount
        var end = span.byteCount &- T.byteCount &+ 1 // One past the last offset still to test.
        let head = SIMD16<UInt8>(repeating: pattern[0])
        let tail = SIMD16<UInt8>(repeating: pattern[T.byteCount &- 1])
        while end &- 16 >= first {
            let offset = end &- 16
            let candidates = unsafe Load.candidates(in: span, at: offset, byteCount: T.byteCount, head: head, tail: tail)
            if unlikely(any(candidates)) {
                // As in `firstByteOffset(of:)`, the last set lane: lane i is bit 4i + 3 of the nibble mask.
                let lanes = ByteMatches(unsafe Load.matches(of: pattern, in: span, at: offset)).nibbleMask
                if lanes != 0 { return offset &+ (63 &- lanes.leadingZeroBitCount) &>> 2 }
            }
            end = offset
        }
        while end > first {
            end &-= 1
            if unsafe Load.group(T.self, from: span, at: end) == pattern { return end }
        }
        return nil
    }
}

// MARK: - Unchecked loads

/// Unchecked loads from a span. Callers check bounds first.
///
/// Unsafe, and the one place `Bytes` reads memory without a check of its own: every caller checks that the
/// bytes it reads are in bounds first, once per read or once per bulk operation, and the offsets these take
/// are derived from that check. Unchecked because the standard library's checked `RawSpan.load` measured
/// far slower here (baseline `pre-safety` against `safe1`): its check also needs `offset >= 0`, which the
/// cursor doesn't state to the optimizer (stating it stops loops of reads from vectorizing, see
/// `_assumeInvariant`), so the check isn't folded into the caller's. Field-by-field parsing took 24% more
/// instructions, two-load widths (`Byte3`, `Byte5`–`Byte15`) 2–8x more, and bulk loops stopped vectorizing.
@usableFromInline @unsafe
enum Load {
    /// The `I` at `offset`, in native byte order.
    ///
    /// - Parameters:
    ///   - span: The bytes to load from.
    ///   - offset: The byte offset of the first byte.
    /// - Returns: The integer.
    @unsafe @inlinable @inline(__always)
    static func native<I: FixedWidthInteger & ConvertibleFromBytes>(_: I.Type, from span: RawSpan, at offset: Int) -> I {
        unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: I.self)
    }

    /// Which of the 16 offsets from `offset` hold a `byteCount`-byte run starting with `head` and ending
    /// with `tail` (both splatted). Reads `offset ..< offset + 15 + byteCount`.
    ///
    /// - Parameters:
    ///   - span: The bytes to search.
    ///   - offset: The first of the 16 starting offsets.
    ///   - byteCount: The length of the run.
    ///   - head: The run's first byte, in every lane.
    ///   - tail: The run's last byte, in every lane.
    /// - Returns: A mask with a lane set for each offset whose first and last bytes match.
    @unsafe @inlinable @inline(__always)
    static func candidates(
        in span: RawSpan, at offset: Int, byteCount: Int, head: SIMD16<UInt8>, tail: SIMD16<UInt8>
    ) -> SIMDMask<SIMD16<Int8>> {
        let starts = unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
        let ends = unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ byteCount &- 1, as: SIMD16<UInt8>.self)
        return (starts .== head) .& (ends .== tail)
    }

    /// Which of the 16 offsets from `offset` hold all of `pattern`: each of its bytes compared with the 16 bytes that
    /// many on (one load and one comparison a byte, unrolled for the group's size). Reads the same bytes as
    /// ``candidates(in:at:byteCount:head:tail:)``: `offset ..< offset + 15 + T.byteCount`.
    ///
    /// - Parameters:
    ///   - pattern: The bytes to find.
    ///   - span: The bytes to search.
    ///   - offset: The first of the 16 starting offsets.
    /// - Returns: A mask with a lane set for each offset where `pattern` starts.
    @unsafe @inlinable @inline(__always)
    static func matches<T: ByteGroup>(of pattern: T, in span: RawSpan, at offset: Int) -> SIMDMask<SIMD16<Int8>> {
        var matches = SIMDMask<SIMD16<Int8>>(repeating: true)
        for index in 0..<T.byteCount {
            let bytes = unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ index, as: SIMD16<UInt8>.self)
            matches .&= bytes .== SIMD16(repeating: pattern[index])
        }
        return matches
    }

    /// Like ``group(_:from:at:)``, tuned for loops over consecutive groups. Three-byte groups load each
    /// byte separately, which the vectorizer turns into NEON `ld3` (de-interleaving 48 bytes into three
    /// vectors): 46% more throughput in a loop than two overlapping 16-bit loads (13 → 19 GB/s), but one
    /// load more for a single read. Five- to seven-byte groups have no such instruction and stay faster
    /// with overlapping loads.
    ///
    /// - Parameters:
    ///   - span: The bytes to load from.
    ///   - offset: The byte offset of the group.
    /// - Returns: The group.
    @unsafe @inlinable @inline(__always)
    static func streamingGroup<T: ByteGroup>(_: T.Type, from span: RawSpan, at offset: Int) -> T {
        guard T.byteCount == 3 else { return unsafe group(T.self, from: span, at: offset) }
        let first = unsafe UInt32(native(UInt8.self, from: span, at: offset))
        let second = unsafe UInt32(native(UInt8.self, from: span, at: offset &+ 1))
        let third = unsafe UInt32(native(UInt8.self, from: span, at: offset &+ 2))
        return T(littleEndian: T.Integer(truncatingIfNeeded: first | second &<< 8 | third &<< 16))
    }

    /// The `count` (1 through 8) bytes at `offset`, as a little-endian integer. Like ``group(_:from:at:)``,
    /// odd counts use two overlapping loads.
    ///
    /// - Parameters:
    ///   - count: The number of bytes, 1 through 8.
    ///   - span: The bytes to load from.
    ///   - offset: The byte offset of the first byte.
    /// - Returns: The bytes, the first in the low bits.
    @unsafe @inlinable @inline(__always)
    static func block(_ count: Int, from span: RawSpan, at offset: Int) -> UInt64 {
        switch count {
        case 1:
            return unsafe UInt64(native(UInt8.self, from: span, at: offset))
        case 2:
            return unsafe UInt64(little(UInt16.self, from: span, at: offset))
        case 3:
            let low = unsafe UInt64(little(UInt16.self, from: span, at: offset))
            return unsafe low | UInt64(little(UInt16.self, from: span, at: offset &+ 1)) &<< 8
        case 4:
            return unsafe UInt64(little(UInt32.self, from: span, at: offset))
        case 5, 6, 7:
            let low = unsafe UInt64(little(UInt32.self, from: span, at: offset))
            return unsafe low | UInt64(little(UInt32.self, from: span, at: offset &+ count &- 4)) &<< (8 &* (count &- 4))
        default:
            return unsafe little(UInt64.self, from: span, at: offset)
        }
    }

    /// The little-endian `I` at `offset`.
    ///
    /// - Parameters:
    ///   - span: The bytes to load from.
    ///   - offset: The byte offset of the first byte.
    /// - Returns: The integer.
    @unsafe @inlinable @inline(__always)
    static func little<I: FixedWidthInteger & ConvertibleFromBytes>(_: I.Type, from span: RawSpan, at offset: Int) -> I {
        unsafe I(littleEndian: native(I.self, from: span, at: offset))
    }

    /// The `T.byteCount` bytes at `offset`. Widths between the standard integer sizes use two overlapping
    /// loads of the next size down, so every width is at most two loads and never reads out of bounds.
    ///
    /// - Parameters:
    ///   - span: The bytes to load from.
    ///   - offset: The byte offset of the group.
    /// - Returns: The group.
    /// - Precondition: `T.byteCount` is 2 through 16.
    @unsafe @inlinable @inline(__always)
    static func group<T: ByteGroup>(_: T.Type, from span: RawSpan, at offset: Int) -> T {
        let count = T.byteCount
        switch count {
        case 2:
            return unsafe T(littleEndian: T.Integer(truncatingIfNeeded: little(UInt16.self, from: span, at: offset)))
        case 3:
            let low = unsafe UInt32(little(UInt16.self, from: span, at: offset))
            let high = unsafe UInt32(little(UInt16.self, from: span, at: offset &+ 1))
            return T(littleEndian: T.Integer(truncatingIfNeeded: low | high &<< 8))
        case 4:
            return unsafe T(littleEndian: T.Integer(truncatingIfNeeded: little(UInt32.self, from: span, at: offset)))
        case 5, 6, 7:
            let low = unsafe UInt64(little(UInt32.self, from: span, at: offset))
            let high = unsafe UInt64(little(UInt32.self, from: span, at: offset &+ count &- 4))
            return T(littleEndian: T.Integer(truncatingIfNeeded: low | high &<< (8 &* (count &- 4))))
        case 8:
            return unsafe T(littleEndian: T.Integer(truncatingIfNeeded: little(UInt64.self, from: span, at: offset)))
        case 16:
            // One 128-bit load. Building 16 bytes from 64-bit halves like 9–15 measured slower in loops
            // (32 against 56 GB/s for big-endian `Byte16`): the cost model then keeps the loop scalar.
            return unsafe T(littleEndian: T.Integer(truncatingIfNeeded: little(UInt128.self, from: span, at: offset)))
        case 9...15:
            // Build the two 64-bit halves separately (the high half is the top `count - 8` bytes of the
            // second load), so no operation crosses them: LLVM won't vectorize 128-bit arithmetic, but once
            // the halves are independent it splits the value into two 64-bit lanes and vectorizes those.
            let low = unsafe little(UInt64.self, from: span, at: offset)
            let high = unsafe little(UInt64.self, from: span, at: offset &+ count &- 8) &>> (8 &* (16 &- count))
            return T(littleEndian: T.Integer(truncatingIfNeeded: UInt128(high) &<< 64 | UInt128(low)))
        default:
            preconditionFailure("\(T.self).byteCount must be 2 through 16")
        }
    }
}

// MARK: - Positioned reads

public extension RawSpan {
    /// The byte at `offset`, as a number: `load(fromByteOffset: offset, as: UInt8.self)` with its bounds check as one
    /// unsigned compare.
    ///
    /// ```swift
    /// let tag = der.byte(at: 0)
    /// ```
    ///
    /// - Parameter offset: The byte's offset, 0 through `byteCount - 1`.
    /// - Returns: The byte.
    /// - Precondition: `offset` is within the span.
    @inlinable @inline(__always)
    func byte(at offset: Int) -> UInt8 {
        // One unsigned compare, then an unchecked load: the checked load's own test didn't always fold into it
        // (HTTPBytes' Accept weights took 7–9% more instructions than with the load alone).
        precondition(UInt(bitPattern: offset) < UInt(bitPattern: byteCount), "byte offset out of range")
        // Unsafe: an unchecked load. Safe: `offset` is within the span (just checked).
        return unsafe unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self)
    }

    /// The `count` bytes at `offset` (0 through 8) as an unsigned integer in `byteOrder`: a field whose width the
    /// data gives (a DER length, a small `INTEGER`, an RSA exponent), with one load rather than a loop.
    ///
    /// ```swift
    /// let length = der.integer(at: 2, byteCount: Int(first & 0x7F), .bigEndian) // DER's long-form length
    /// ```
    ///
    /// Where 8 bytes fit from `offset`, or end at `offset + count`, one 8-byte load and a shift; only a span shorter
    /// than 8 bytes is read a byte at a time.
    ///
    /// - Parameters:
    ///   - offset: The first byte's offset.
    ///   - count: How many bytes: 0 (the value is 0) through 8.
    ///   - byteOrder: The field's byte order.
    /// - Returns: The integer, unsigned.
    /// - Precondition: `count` is 0 through 8, and the bytes are within the span.
    @inlinable @inline(__always)
    func integer(at offset: Int, byteCount count: Int, _ byteOrder: ByteOrder) -> UInt64 {
        // Three unsigned compares: `count` 0...8 and `offset` within the span first, so the subtraction can't wrap.
        precondition(
            UInt(bitPattern: count) <= 8 && UInt(bitPattern: offset) <= UInt(bitPattern: byteCount)
                && UInt(bitPattern: count) <= UInt(bitPattern: byteCount &- offset),
            "bytes outside the span, or more than 8"
        )
        guard count > 0 else { return 0 }
        let shift = UInt64(64 &- 8 &* count)
        if byteCount &- offset >= 8 {
            // Unsafe: an unchecked load. Safe: 8 bytes fit from `offset` (just checked). The field is its first
            // `count` bytes.
            let raw = unsafe UInt64(littleEndian: unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
            return switch byteOrder { // A `switch`: the standard library's `ByteOrder.==` is a call.
            case .bigEndian: raw.byteSwapped &>> shift
            case .littleEndian: (raw &<< shift) &>> shift
            }
        }
        if offset &+ count >= 8 {
            // Unsafe: an unchecked load. Safe: the 8 bytes end at `offset + count`, within the span, and start at or
            // after 0 (just checked). The field is their last `count` bytes.
            let raw = unsafe UInt64(littleEndian: unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ count &- 8, as: UInt64.self))
            return switch byteOrder {
            case .bigEndian: (raw.byteSwapped &<< shift) &>> shift
            case .littleEndian: raw &>> shift
            }
        }
        // A span shorter than 8 bytes.
        var value: UInt64 = 0
        for index in 0..<count {
            let byte = UInt64(byte(at: offset &+ index))
            switch byteOrder {
            case .bigEndian: value = value &<< 8 | byte
            case .littleEndian: value |= byte &<< UInt64(8 &* index)
            }
        }
        return value
    }

    /// The `T.byteCount` bytes at `offset` as an integer in `byteOrder`: one value where the data says it is,
    /// without a cursor.
    ///
    /// ```swift
    /// let magic = try file.read(Byte4.self, .littleEndian, at: 8) // UInt32
    /// ```
    ///
    /// - Parameters:
    ///   - type: The byte group to read, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the field.
    ///   - offset: Where the bytes start: any integer type, as offsets read from the data come.
    /// - Returns: The integer, unsigned.
    /// - Throws: ``BytesError/invalidValue`` if `offset` is negative or beyond `Int`;
    ///   ``BytesError/insufficientData`` if the bytes pass the end.
    @export(implementation) @inline(__always)
    func read<T: ByteGroup>(_ type: T.Type, _ byteOrder: ByteOrder, at offset: some BinaryInteger) throws(BytesError) -> T.Integer {
        // As `seek(toByteOffset:)` and a read after it. `byteCount >= T.byteCount` first, so the subtraction can't
        // wrap (a single unsigned compare would pass every offset in a span shorter than `T`).
        guard let start = Int(exactly: offset), start >= 0 else { throw .invalidValue }
        guard byteCount >= T.byteCount && start <= byteCount &- T.byteCount else { throw .insufficientData }
        // Unsafe: an unchecked load. Safe: `T.byteCount` bytes fit from `start` (just checked).
        return unsafe Load.group(T.self, from: self, at: start).integer(byteOrder)
    }

    /// The record at `offset`, by its own initializer (its fields' byte order is its own, such as a
    /// `@BinaryRecord(.littleEndian)` type's): a header the data points to, without a cursor.
    ///
    /// ```swift
    /// let locator = try archive.read(Zip64Locator.self, at: eocdOffset - 20)
    /// ```
    ///
    /// - Parameters:
    ///   - type: The type to read.
    ///   - offset: Where the record starts: any integer type, as offsets read from the data come.
    /// - Returns: The value.
    /// - Throws: ``BytesError/invalidValue`` if `offset` is negative or beyond `Int`; otherwise what `T`'s
    ///   initializer throws (``BytesError/insufficientData`` if the record passes the end).
    @export(implementation) @inline(__always)
    func read<T: BinaryParsable>(_ type: T.Type, at offset: some BinaryInteger) throws(BytesError) -> T {
        var reader = try AlignedBytesReader(self, atByteOffset: offset)
        return try T(parsing: &reader)
    }

    /// The record at `offset` in `byteOrder`, by its own initializer: a header the data points to, in an order
    /// the data chose, without a cursor.
    ///
    /// - Parameters:
    ///   - type: The type to read.
    ///   - byteOrder: The byte order of the record's fields. A constant order compiles one initializer; a
    ///     run-time one, both.
    ///   - offset: Where the record starts: any integer type, as offsets read from the data come.
    /// - Returns: The value.
    /// - Throws: ``BytesError/invalidValue`` if `offset` is negative or beyond `Int`; otherwise what `T`'s
    ///   initializer throws (``BytesError/insufficientData`` if the record passes the end).
    @export(implementation) @inline(__always)
    func read<T: ByteOrderedParsable>(_ type: T.Type, _ byteOrder: ByteOrder, at offset: some BinaryInteger) throws(BytesError) -> T {
        switch byteOrder {
        case .littleEndian:
            var reader = try LittleEndianBytesReader(self, atByteOffset: offset)
            return try T(parsing: &reader)
        case .bigEndian:
            var reader = try BigEndianBytesReader(self, atByteOffset: offset)
            return try T(parsing: &reader)
        }
    }

    /// The bytes from `offset` on: empty if `offset` is at or past the end, or negative. For a check that is
    /// simply false where the data runs out, such as a record's `hasMagic` at an offset the data gave.
    ///
    /// ```swift
    /// if CentralDirectoryHeader.hasMagic(archive.bytes(from: directoryOffset)) { … }
    /// ```
    ///
    /// - Parameter offset: The first byte's offset: any integer type, as offsets read from the data come.
    /// - Returns: The bytes from `offset` to the end, or an empty span at the end.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    func bytes(from offset: some BinaryInteger) -> RawSpan {
        let start = offset < 0 ? byteCount : Int(clamping: offset)
        return extracting(droppingFirst: min(start, byteCount))
    }
}

// MARK: - Comparing and searching

public extension RawSpan {
    /// Whether the span starts with `prefix`'s bytes: one load and a compare, and `false` if the span is
    /// shorter.
    ///
    /// ```swift
    /// let isShared = topic.span.bytes.hasPrefix(Byte7(ascii: "$share/"))
    /// ```
    ///
    /// - Parameter prefix: The bytes to compare with the start of the span.
    /// - Returns: `true` if the span starts with `prefix`.
    @export(implementation) @inline(__always)
    func hasPrefix<T: ByteGroup>(_ prefix: T) -> Bool {
        // Unsafe: an unchecked load. Safe: the span has at least `T.byteCount` bytes (checked first).
        guard byteCount >= T.byteCount else { return false }
        return unsafe Load.group(T.self, from: self, at: 0) == prefix
    }

    /// Whether the span starts with `prefix`: `false` if it's empty. The one-byte form of
    /// ``hasPrefix(_:)-(T)``, for a `Byte` (not a ``ByteGroup``), such as a one-byte magic number.
    ///
    /// - Parameter prefix: The byte to compare with the span's first.
    /// - Returns: `true` if the span starts with `prefix`.
    @inlinable @inline(__always)
    func hasPrefix(_ prefix: Byte) -> Bool {
        // Unsafe: an unchecked load. Safe: the span has a byte (checked first).
        guard byteCount >= 1 else { return false }
        return unsafe Load.native(UInt8.self, from: self, at: 0) == prefix.rawValue
    }

    /// Whether the span starts with `text`'s UTF-8 bytes, of any length: `false` if the span is shorter.
    ///
    /// ```swift
    /// guard file.hasPrefix("%PDF-") else { … }
    /// ```
    ///
    /// For up to 16 bytes, a ``ByteGroup`` literal (`hasPrefix(Byte5(ascii: "%PDF-"))`) is one load; this compares
    /// 16 bytes at a time, as ``bytesEqual(_:)`` does. A one-character literal is a `Byte` (``hasPrefix(_:)-(Byte)``),
    /// so a non-ASCII one needs `as StaticString`: `hasPrefix("\u{FEFF}" as StaticString)` for a UTF-8 byte order mark.
    ///
    /// - Parameter text: The text, usually a literal.
    /// - Returns: `true` if the span starts with `text`.
    @inlinable @inline(__always) @_disfavoredOverload
    func hasPrefix(_ text: StaticString) -> Bool {
        text.withUTF8Buffer { utf8 in
            // Unsafe: views the literal's bytes. Safe: only within this closure, where they're valid.
            let other = unsafe RawSpan(_unsafeElements: utf8)
            return byteCount >= other.byteCount && extracting(first: other.byteCount).bytesEqual(other)
        }
    }

    /// Whether the span's bytes are the start of `text`'s UTF-8 bytes: the span is `text` cut short, or all of it.
    /// `false` if the span is longer than `text`; `true` if it's empty.
    ///
    /// ```swift
    /// // A file cut inside its 80-byte signature still reads as that format.
    /// let looksLikeStuffIt = head.byteCount >= 16 && head.isPrefix(of: "StuffIt (c)1997-")
    /// ```
    ///
    /// - Parameter text: The text, usually a literal.
    /// - Returns: `true` if `text` starts with the span's bytes.
    @inlinable @inline(__always)
    func isPrefix(of text: StaticString) -> Bool {
        text.withUTF8Buffer { utf8 in
            // Unsafe: views the literal's bytes. Safe: only within this closure, where they're valid.
            let other = unsafe RawSpan(_unsafeElements: utf8)
            return byteCount <= other.byteCount && bytesEqual(other.extracting(first: byteCount))
        }
    }

    /// Whether every byte of the span is zero (`true` if it's empty): reserved fields, padding, a format's zero
    /// blocks. 16 bytes at a time, as ``bytesEqual(_:)`` compares.
    ///
    /// ```swift
    /// guard header.extracting(12..<16).isAllZeros else { throw .invalidValue }
    /// ```
    @inlinable
    var isAllZeros: Bool {
        let count = byteCount
        guard count >= 16 else {
            switch count {
            case 8...:
                return load(fromByteOffset: 0, as: UInt64.self) | load(fromByteOffset: count &- 8, as: UInt64.self) == 0
            case 4...:
                return load(fromByteOffset: 0, as: UInt32.self) | load(fromByteOffset: count &- 4, as: UInt32.self) == 0
            default:
                var bits: UInt8 = 0
                for offset in 0..<count {
                    bits |= load(fromByteOffset: offset, as: UInt8.self)
                }
                return bits == 0
            }
        }
        var bits = SIMD16<UInt8>.zero
        var offset = 0
        let last = count &- 16
        while offset < last {
            // Unsafe: an unchecked load. Safe: `0 <= offset < count - 16`.
            bits |= unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
            offset &+= 16
        }
        bits |= load(fromByteOffset: last, as: SIMD16<UInt8>.self)
        let words = bitCast(bits, to: SIMD2<UInt64>.self)
        return words[0] | words[1] == 0
    }

    /// Whether the span ends with `suffix`'s bytes: one load and a compare, and `false` if the span is
    /// shorter.
    ///
    /// ```swift
    /// let padded = text.hasSuffix(Byte2(ascii: "=="))
    /// ```
    ///
    /// - Parameter suffix: The bytes to compare with the end of the span.
    /// - Returns: `true` if the span ends with `suffix`.
    @export(implementation) @inline(__always)
    func hasSuffix<T: ByteGroup>(_ suffix: T) -> Bool {
        // Unsafe: an unchecked load. Safe: the span has at least `T.byteCount` bytes (checked first).
        guard byteCount >= T.byteCount else { return false }
        return unsafe Load.group(T.self, from: self, at: byteCount &- T.byteCount) == suffix
    }

    /// How far the bytes at `first` and at `second` agree, counting from `start` (bytes before it are taken
    /// as agreeing) up to `maxLength`: the length of a match, in an LZ77 compressor.
    ///
    /// ```swift
    /// // A candidate whose first 4 bytes matched through a hash: extend it.
    /// let length = window.commonPrefixLength(at: position, and: candidate, from: 4, maxLength: 258)
    /// ```
    ///
    /// Checks its bounds once, then compares 8 bytes at a time with unchecked loads (the first difference is
    /// the XOR's trailing zeros over 8), then byte by byte. The check is a single sign test of the bounds
    /// ORed together, about eight instructions per call: as much as a short match's comparison, so a match
    /// finder calling it per candidate ran 3–18% more instructions. Hot loops whose bounds are proven once
    /// use ``unsafeCommonPrefixLength(at:and:from:maxLength:)``.
    ///
    /// - Parameters:
    ///   - first: The offset of one run of bytes.
    ///   - second: The offset of the other. The two may overlap (a run of repeated bytes).
    ///   - start: How many bytes are already known to agree, 0 through `maxLength`.
    ///   - maxLength: The longest match to report; both runs must have this many bytes in the span.
    /// - Returns: The number of leading bytes that agree, `start` through `maxLength`.
    /// - Precondition: The offsets are 0 or more, `start` is between 0 and `maxLength`, and `maxLength` bytes
    ///   fit in the span from both offsets.
    @inlinable @inline(__always)
    func commonPrefixLength(at first: Int, and second: Int, from start: Int = 0, maxLength: Int) -> Int {
        // Every bound non-negative at once: the OR of non-negative numbers is non-negative. `byteCount - maxLength`
        // non-negative keeps `room` from wrapping (it's then at least `-max(first, second)`): without it, an offset
        // and a length that together pass `byteCount + 2^63` wrapped `room` back to non-negative.
        let room = byteCount &- (first > second ? first : second) &- maxLength
        precondition(
            first | second | start | (maxLength &- start) | (byteCount &- maxLength) | room >= 0,
            "Comparing bytes outside a span"
        )
        // Unsafe: unchecked loads. Safe: the precondition is the unchecked form's requirement.
        return unsafe unsafeCommonPrefixLength(at: first, and: second, from: start, maxLength: maxLength)
    }

    /// ``commonPrefixLength(at:and:from:maxLength:)`` without its bounds check, for match finders that prove
    /// the bounds once (a window that ends at least `maxLength` bytes past every position searched).
    ///
    /// - Parameters:
    ///   - first: The offset of one run of bytes.
    ///   - second: The offset of the other.
    ///   - start: How many bytes are already known to agree, 0 through `maxLength`.
    ///   - maxLength: The longest match to report.
    /// - Returns: The number of leading bytes that agree, `start` through `maxLength`.
    ///
    /// Unsafe: reads `first ..< first + maxLength` and `second ..< second + maxLength` unchecked. The caller
    /// must keep both within the span, the offsets 0 or more, and `start` between 0 and `maxLength`.
    @unsafe @inlinable @inline(__always)
    func unsafeCommonPrefixLength(at first: Int, and second: Int, from start: Int = 0, maxLength: Int) -> Int {
        var length = start
        while length &+ 8 <= maxLength {
            let difference = unsafe Load.little(UInt64.self, from: self, at: first &+ length)
                ^ Load.little(UInt64.self, from: self, at: second &+ length)
            if difference != 0 { return length &+ difference.trailingZeroBitCount &>> 3 }
            length &+= 8
        }
        while length < maxLength {
            let same = unsafe Load.native(UInt8.self, from: self, at: first &+ length) == Load.native(UInt8.self, from: self, at: second &+ length)
            guard same else { break }
            length &+= 1
        }
        return length
    }

    /// The offset of the first occurrence of `pattern` at or after `start`, or `nil`: as
    /// ``GenericBytesReader/firstByteOffset(of:)``, 16 positions at a time.
    ///
    /// ```swift
    /// let marker = input.firstByteOffset(of: [0x00, 0x00, 0xFF, 0xFF] as Byte4, from: position)
    /// ```
    ///
    /// - Parameters:
    ///   - pattern: The bytes to find.
    ///   - start: Where to start looking, 0 through `byteCount`.
    /// - Returns: The offset of the first match, or `nil` if there is none.
    @export(implementation)
    func firstByteOffset<T: ByteGroup>(of pattern: T, from start: Int = 0) -> Int? {
        precondition(start >= 0 && start <= byteCount, "A search starting outside the span")
        var reader = BytesReader(self)
        reader._byteOffset = start
        return reader.firstByteOffset(of: pattern)
    }
}

public extension String {
    /// A string of the UTF-8 that `body` writes with an ``AlignedBytesWriter`` over `utf8Capacity` bytes: one
    /// allocation (none for 15 bytes or fewer). UTF-8 is whole bytes, so the writer has no bit state.
    ///
    /// ```swift
    /// let text = try String(utf8Capacity: Base64.encodedByteCount(of: bytes.byteCount)) { (writer) throws(BytesError) in
    ///     try Base64.encode(bytes, into: &writer)
    /// }
    /// ```
    ///
    /// Bytes that aren't valid UTF-8 are repaired, as `String(decoding:as:)` does; ASCII needs no repair.
    /// Annotate the closure's error type in hot code; see ``Swift/Array/init(byteCapacity:bitOrder:writing:)``.
    ///
    /// - Parameters:
    ///   - utf8Capacity: The most bytes `body` can write.
    ///   - body: Writes the UTF-8; the string is as long as what it wrote.
    /// - Throws: Whatever `body` throws, such as ``BytesError/insufficientCapacity`` if it writes more than
    ///   `utf8Capacity` bytes.
    @export(implementation) @inline(always)
    init<E: Error>(utf8Capacity: Int, writing body: (inout AlignedBytesWriter) throws(E) -> Void) throws(E) {
        // Unsafe: the string's uninitialized storage, which only this initializer exposes (no `OutputSpan`
        // initializer is public). Safe: the writer covers exactly the `utf8Capacity` bytes the initializer
        // allocated, and the initializer gets back the count written, which the writer keeps within them.
        // The initializer rethrows `body`'s error as it is. (Capturing it in a variable instead, and throwing
        // it after, cost more on the success path: Base64's `encodedString`, +1.2% at 40 bytes.)
        // Not swiftlang/swift#90291 (a typed closure through an untyped generic `rethrows` API): this
        // initializer isn't generic over its result, and the compiler boxes `E` into the `any Error` it
        // throws and casts it back (checked with `-sil-verify-all` at -O and -Onone, 2026-11-19; the tests
        // throw an error with a payload through it).
        do throws(E) {
            self = try String(unsafeUninitializedCapacity: utf8Capacity) { buffer throws(E) in
                var writer = unsafe AlignedBytesWriter(MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(buffer)))
                try body(&writer)
                return writer.byteCount
            }
        } catch {
            throw error
        }
    }

    /// A string of the UTF-8 that `body` writes, for a body that can't fail: an exactly sized encoding,
    /// say, with `try!` inside. See the throwing `init(utf8Capacity:writing:)`.
    ///
    /// ```swift
    /// let text = String(utf8Capacity: count) { writer in try! Base64.encode(bytes, into: &writer) }
    /// ```
    ///
    /// A little cheaper than the throwing form: Base64's `encodedString` took 984 instructions per call at
    /// 40 bytes this way, 994 with the throwing form and `try!` around it (1,290 and 1,300 at 64 bytes).
    ///
    /// - Parameters:
    ///   - utf8Capacity: The most bytes `body` can write.
    ///   - body: Writes the UTF-8; the string is as long as what it wrote.
    @inlinable @inline(always)
    init(utf8Capacity: Int, writing body: (inout AlignedBytesWriter) -> Void) {
        // Unsafe and safe as for the throwing form.
        self = String(unsafeUninitializedCapacity: utf8Capacity) { buffer in
            var writer = unsafe AlignedBytesWriter(MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(buffer)))
            body(&writer)
            return writer.byteCount
        }
    }

    /// A string of the UTF-8 in `bytes`, repairing what isn't valid (each ill-formed sequence becomes U+FFFD), as
    /// the standard library's `String(decoding:as:)` does for a collection of bytes, which a span isn't. For names and
    /// messages read from data; `UTF8Span(validating:)` then `String(copying:)` rejects invalid UTF-8 instead.
    ///
    /// ```swift
    /// let name = String(decoding: try reader.read(byteCount: length), as: UTF8.self)
    /// ```
    ///
    /// - Parameters:
    ///   - bytes: The UTF-8.
    ///   - encoding: `UTF8.self`.
    @inlinable
    init(decoding bytes: RawSpan, as encoding: UTF8.Type) {
        // Unsafe: the span's memory as a buffer pointer. Safe: only read, inside the closure, by the standard library's
        // decoding initializer, which copies it.
        self = bytes.withUnsafeBytes { buffer in unsafe String(decoding: buffer, as: UTF8.self) }
    }
}

public extension StaticString {
    /// The literal's UTF-8 as a span that lives forever: constant data in the binary, never moved or freed. For
    /// comparing read bytes with a literal (`method.bytesEqual(("GET" as StaticString).bytes)`), with no `String`, or a
    /// table of names kept as one literal.
    ///
    /// - Precondition: The literal is stored as UTF-8 (every string literal is; a `StaticString` made from a single
    ///   `Unicode.Scalar` isn't).
    @inlinable @inline(__always)
    var bytes: RawSpan {
        @_lifetime(immortal)
        get {
            // Unsafe (the next two): a span over a raw pointer, its lifetime overridden to immortal. Safe: a literal's
            // bytes are constant data in the binary, `utf8CodeUnitCount` of them at an address that never changes and
            // is never freed (`utf8Start` checks the literal is stored as UTF-8).
            let buffer = unsafe UnsafeRawBufferPointer(start: utf8Start, count: utf8CodeUnitCount)
            return unsafe _overrideLifetime(RawSpan(_unsafeBytes: buffer), borrowing: ())
        }
    }
}
