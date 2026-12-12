// Integers stored in a variable number of bytes: LEB128 (MQTT, Protocol Buffers, DWARF, WebAssembly), QUIC's
// variable-length integers (QUIC, HTTP/3, QPACK), and any other an `IntegerEncoding` describes (DER's lengths, in
// BytesCrypto). One family of reads and writes takes any of them as a value: the integer itself, or as the length of
// a section, a span, or text. Reads are atomic, as everywhere: a read that throws consumes nothing, and
// `insufficientData` (more data may help) is kept apart from `invalidValue` (it can't).

/// A way of storing an unsigned integer in bytes, usually in as few as its value needs: passed to the reads and
/// writes that take one, such as ``GenericBytesReader/read(_:)->UInt64`` and
/// ``GenericBytesReader/read(sectionPrefixedBy:)``.
///
/// ```swift
/// let remainingLength = try reader.read(.leb128(maxByteCount: 4, requiringMinimal: true))   // MQTT
/// var frame = try reader.read(sectionPrefixedBy: .quic)                                       // an HTTP/3 frame's payload
/// try writer.write(UInt64(payload.byteCount), as: .quic)
/// ```
///
/// A conformer's methods are called on a concrete type in specialized code: make them `@inlinable
/// @inline(__always)`, with the common short form inline and anything longer out of line, as ``LEB128`` does.
public protocol IntegerEncoding: Sendable {
    /// The most bytes an integer takes.
    var maximumByteCount: Int { get }

    /// The integer at `offset` in `bytes`, and how many bytes it takes; or, as a byte count of 0 or less, why
    /// there isn't one.
    ///
    /// A positive byte count means the whole integer is in `bytes`: `offset + byteCount <= bytes.byteCount`.
    /// Otherwise the value is ignored, and the reads that call this throw ``BytesError/insufficientData`` for a
    /// byte count of 0 (`bytes` ends inside the integer: more data may help) and ``BytesError/invalidValue`` for
    /// a negative one (it breaks the encoding's rules: too long, not minimal where that's required, too large).
    ///
    /// The failure is in the result rather than thrown because Swift 6.4 doesn't devirtualize a requirement
    /// that throws: called through a generic read, even on a concrete type, a throwing `decode` would be an
    /// indirect call through the witness table per integer (`LESSONS.md`, 2026-12-06).
    ///
    /// - Parameters:
    ///   - bytes: The bytes to read.
    ///   - offset: Where the integer starts, 0 through `bytes.byteCount`.
    /// - Returns: The value and the number of bytes it took; or a byte count of 0 (incomplete) or −1 (invalid).
    func decode(_ bytes: RawSpan, at offset: Int) -> (value: UInt64, byteCount: Int)

    /// The number of bytes `value` takes, or `nil` if this encoding can't store it.
    ///
    /// - Parameter value: The value to store.
    /// - Returns: The byte count, 1 through ``maximumByteCount``, or `nil`.
    func byteCount(of value: UInt64) -> Int?

    /// Stores `value` in `byteCount` bytes at `offset`.
    ///
    /// - Parameters:
    ///   - value: The value to store.
    ///   - byteCount: Its byte count, ``byteCount(of:)``.
    ///   - bytes: The buffer to write into, with `byteCount` bytes from `offset`.
    ///   - offset: Where the integer starts.
    func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int)
}

// MARK: - LEB128

/// Unsigned LEB128, the variable-length integer of MQTT ("Variable Byte Integer"), Protocol Buffers ("varint"),
/// WebAssembly, and DWARF: 7 bits per byte, least significant group first, the high bit set on every byte but the
/// last.
///
/// ```swift
/// let remainingLength = try reader.read(.leb128(maxByteCount: 4))   // MQTT allows up to 4 bytes
/// try writer.write(remainingLength, as: .leb128())
/// ```
///
/// Padded encodings, such as `80 00` for 0, are read as DWARF and WebAssembly allow, unless `requiringMinimal`:
/// then one not in the fewest bytes (MQTT requires them) is ``BytesError/invalidValue``. A tenth byte holds only the
/// 64th bit: one above 1 is invalid too, unless `truncatingOverflow`, which drops its other bits as unrar does (RAR5's
/// "vint", `RawRead::GetV`). A tenth byte with its high bit set, so that an eleventh would follow, is invalid either
/// way (unrar reads it as 0). Single-byte values (below 128) take an inline fast path; longer ones are decoded out of
/// line, 8 bytes at once where 8 remain.
@frozen
public struct LEB128: IntegerEncoding, Hashable {
    /// The longest encoding read, 1 through 10 bytes. Writes of values longer than this throw.
    public let maxByteCount: Int
    /// Whether reads reject an encoding longer than its value needs.
    public let requiringMinimal: Bool
    /// Whether reads drop a tenth byte's bits past the 64th (unrar's `GetV`) rather than reject them.
    public let truncatingOverflow: Bool

    /// LEB128 of at most `maxByteCount` bytes.
    ///
    /// - Parameters:
    ///   - maxByteCount: The longest encoding to accept, 1 through 10.
    ///   - requiringMinimal: Whether to reject an encoding longer than necessary.
    ///   - truncatingOverflow: Whether to drop a tenth byte's bits past the 64th, as unrar reads RAR5's vints, rather
    ///     than reject them. A tenth byte that continues is invalid either way.
    /// - Precondition: `maxByteCount` is 1 through 10.
    @inlinable @inline(__always)
    public init(maxByteCount: Int = 10, requiringMinimal: Bool = false, truncatingOverflow: Bool = false) {
        precondition(maxByteCount >= 1 && maxByteCount <= 10, "LEB128 integers are 1 through 10 bytes")
        self.maxByteCount = maxByteCount
        self.requiringMinimal = requiringMinimal
        self.truncatingOverflow = truncatingOverflow
    }

    /// The number of bytes `value` takes encoded, in the fewest bytes.
    ///
    /// - Parameter value: The value to encode.
    /// - Returns: The byte count, 1 through 10.
    @inlinable @inline(__always)
    public static func byteCount(of value: UInt64) -> Int {
        // One byte per started group of 7 significant bits, and one byte for zero.
        (64 &- (value | 1).leadingZeroBitCount &+ 6) / 7
    }

    /// The largest value that fits in `byteCount` bytes: `2^(7 × byteCount) - 1`, or every bit of a `UInt64`
    /// for 10 bytes.
    ///
    /// - Parameter byteCount: The encoded length, 1 through 10.
    /// - Returns: The largest value.
    /// - Precondition: `byteCount` is 1 through 10.
    @inlinable
    public static func maxValue(byteCount: Int) -> UInt64 {
        precondition(byteCount >= 1 && byteCount <= 10, "LEB128 integers are 1 through 10 bytes")
        return UInt64.lowBitMask(7 &* byteCount) // 70 bits for 10 bytes: every bit
    }

    /// `maxByteCount`.
    @inlinable @inline(__always)
    public var maximumByteCount: Int { maxByteCount }

    /// The fewest bytes `value` takes, or `nil` if that's more than `maxByteCount`.
    ///
    /// - Parameter value: The value to encode.
    /// - Returns: The byte count, or `nil`.
    @inlinable @inline(__always)
    public func byteCount(of value: UInt64) -> Int? {
        let count = Self.byteCount(of: value)
        return count <= maxByteCount ? count : nil
    }

    /// The LEB128 integer at `offset`: see ``IntegerEncoding/decode(_:at:)``.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to read.
    ///   - offset: Where the integer starts, 0 through `bytes.byteCount`.
    /// - Returns: The value and its byte count; a byte count of 0 if `bytes` ends inside it, −1 if it's longer
    ///   than `maxByteCount`, doesn't fit in 64 bits (and not `truncatingOverflow`), or is padded when
    ///   `requiringMinimal`.
    @inlinable @inline(__always)
    public func decode(_ bytes: RawSpan, at offset: Int) -> (value: UInt64, byteCount: Int) {
        // One compare for both ends: a negative offset is a caller's mistake, the end is "wait for more".
        guard likely(UInt(bitPattern: offset) < UInt(bitPattern: bytes.byteCount)) else {
            precondition(offset >= 0, "A negative offset")
            return (0, 0)
        }
        // Unsafe: an unchecked load. Safe: `offset` is in bounds (just checked).
        let first = unsafe Load.native(UInt8.self, from: bytes, at: offset)
        if likely(first < 0x80) { return (UInt64(first), 1) }
        // Two bytes inline too (MQTT's lengths to 16 KiB, most varints in practice); longer, padded, or cut out of
        // line. `maxByteCount` and `requiringMinimal` are usually constants, so their tests fold.
        if maxByteCount >= 2 && bytes.byteCount &- offset >= 2 {
            // Unsafe: an unchecked load. Safe: 2 bytes remain from `offset` (just checked; `offset` is in bounds).
            let pair = unsafe Load.little(UInt16.self, from: bytes, at: offset)
            // The first byte continues (known); the second ends it, and isn't zero when `requiringMinimal`.
            if pair < 0x8000 && (!requiringMinimal || pair >= 0x100) {
                return (UInt64(pair & 0x7F) | UInt64(pair &>> 8) &<< 7, 2)
            }
        }
        return Self._decodeLonger(
            bytes, at: offset, maxByteCount: maxByteCount, requiringMinimal: requiringMinimal, truncatingOverflow: truncatingOverflow
        )
    }

    /// Stores `value` in `byteCount` bytes at `offset` (at least ``IntegerEncoding/byteCount(of:)``; more pads it).
    ///
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - byteCount: The number of bytes to write, 1 through 10.
    ///   - bytes: The buffer to write into.
    ///   - offset: Where the integer starts.
    @inlinable @inline(__always)
    public func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int) {
        guard byteCount > 1 else {
            bytes.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: offset, as: UInt8.self)
            return
        }
        Self._encodeLonger(value, byteCount: byteCount, to: &bytes, at: offset)
    }

    /// The multi-byte case of ``decode(_:at:)``: out of line and not generic, so callers keep their cursor in
    /// registers and specialized code takes no metadata.
    ///
    /// Where 8 bytes remain, one load finds the end (the first byte whose high bit is clear) and the 7-bit groups
    /// are compacted with three mask-shift-or steps; 9- and 10-byte values, and the last 7 bytes of a span, go
    /// byte by byte.
    ///
    /// - Parameters:
    ///   - bytes: The bytes being read.
    ///   - offset: The byte offset of the integer, in bounds.
    ///   - maxByteCount: The longest encoding to accept.
    ///   - requiringMinimal: Whether to reject a padded encoding.
    ///   - truncatingOverflow: Whether to drop a tenth byte's bits past the 64th rather than reject them.
    /// - Returns: The value and the number of bytes it took, or a byte count of 0 or −1, as ``decode(_:at:)``.
    @usableFromInline
    static func _decodeLonger(
        _ bytes: RawSpan, at offset: Int, maxByteCount: Int, requiringMinimal: Bool, truncatingOverflow: Bool
    ) -> (value: UInt64, byteCount: Int) {
        let incomplete = (value: UInt64(0), byteCount: 0), invalid = (value: UInt64(0), byteCount: -1)
        if bytes.byteCount &- offset >= 8 {
            // Unsafe: an unchecked load. Safe: 8 bytes remain from `offset` (just checked).
            let word = unsafe Load.little(UInt64.self, from: bytes, at: offset)
            let ends = ~word & 0x8080_8080_8080_8080
            if ends != 0 {
                let count = ends.trailingZeroBitCount &>> 3 &+ 1 // 2 through 8: the first byte continues.
                guard count <= maxByteCount else { return invalid }
                let groups = (count == 8 ? word : word & (1 &<< UInt64(8 &* count) &- 1)) & 0x7F7F_7F7F_7F7F_7F7F
                // A last byte of zero adds nothing, so fewer bytes would do.
                guard !requiringMinimal || groups &>> UInt64(8 &* (count &- 1)) != 0 else { return invalid }
                // Pairs of 7-bit groups into 14 bits, pairs of those into 28, then the two 28-bit halves.
                var value = groups & 0x007F_007F_007F_007F | (groups & 0x7F00_7F00_7F00_7F00) &>> 1
                value = value & 0x0000_3FFF_0000_3FFF | (value & 0x3FFF_0000_3FFF_0000) &>> 2
                value = value & 0x0000_0000_0FFF_FFFF | (value & 0x0FFF_FFFF_0000_0000) &>> 4
                return (value, count)
            }
            // All 8 bytes continue: too long, or a 9- or 10-byte value for the loop.
            guard maxByteCount > 8 else { return invalid }
        }
        var value: UInt64 = 0
        var index = 0
        while true {
            // Too long first: more data can't fix it, so a streaming caller mustn't wait for any.
            guard index < maxByteCount else { return invalid }
            guard offset &+ index < bytes.byteCount else { return incomplete }
            var byte = bytes.load(fromByteOffset: offset &+ index, as: UInt8.self) // Rare: checked.
            if index == 9 {
                // The tenth byte holds only the 64th bit: the others are invalid, or dropped (unrar's `GetV`). One that
                // continues is invalid either way.
                guard byte <= 1 || truncatingOverflow && byte < 0x80 else { return invalid }
                // What's kept: a last byte that adds nothing is padding to `requiringMinimal` (below).
                byte &= 1
            }
            value |= UInt64(byte & 0x7F) &<< UInt64(7 &* index)
            index &+= 1
            if byte < 0x80 {
                // Only reached for more than one byte: a last byte of zero adds nothing, so fewer would do.
                guard !requiringMinimal || byte != 0 else { return invalid }
                return (value, index)
            }
        }
    }

    /// The multi-byte case of ``encode(_:byteCount:to:at:)``.
    ///
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - byteCount: The number of bytes to write, 2 through 10.
    ///   - bytes: The buffer to write into.
    ///   - offset: The byte offset of the first byte.
    @usableFromInline
    static func _encodeLonger(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int) {
        var remaining = value
        for index in 0..<byteCount {
            let more: UInt8 = index &+ 1 < byteCount ? 0x80 : 0
            bytes.storeBytes(of: UInt8(truncatingIfNeeded: remaining & 0x7F) | more, toByteOffset: offset &+ index, as: UInt8.self)
            remaining &>>= 7
        }
    }
}

public extension IntegerEncoding where Self == LEB128 {
    /// Unsigned LEB128 of at most `maxByteCount` bytes: see ``LEB128``.
    ///
    /// - Parameters:
    ///   - maxByteCount: The longest encoding to accept, 1 through 10.
    ///   - requiringMinimal: Whether to reject an encoding longer than necessary.
    ///   - truncatingOverflow: Whether to drop a tenth byte's bits past the 64th rather than reject them: RAR5's
    ///     vints, read as unrar reads them (`.leb128(truncatingOverflow: true)`).
    /// - Returns: The encoding.
    @inlinable @inline(__always)
    static func leb128(maxByteCount: Int = 10, requiringMinimal: Bool = false, truncatingOverflow: Bool = false) -> LEB128 {
        LEB128(maxByteCount: maxByteCount, requiringMinimal: requiringMinimal, truncatingOverflow: truncatingOverflow)
    }
}

// MARK: - QUIC

/// QUIC's variable-length integer (RFC 9000 §16), also HTTP/3's and QPACK's: the first byte's top two bits give the
/// length (1, 2, 4, or 8 bytes), the remaining 6, 14, 30, or 62 bits the value, big-endian. Values up to 2^62 − 1.
///
/// ```swift
/// let frameType = try reader.read(.quic)
/// var payload = try reader.read(sectionPrefixedBy: .quic)
/// ```
///
/// Decoding is one bounds check and one load, with no loop; encodings longer than needed are accepted (RFC 9000
/// allows them, except where a protocol says otherwise, as for frame types: check those yourself).
@frozen
public struct QUICVarint: IntegerEncoding, Hashable {
    /// The largest value: 2^62 − 1.
    public static let maxValue: UInt64 = 1 &<< 62 &- 1

    /// QUIC's encoding.
    @inlinable @inline(__always)
    public init() {}

    /// 8.
    @inlinable @inline(__always)
    public var maximumByteCount: Int { 8 }

    /// The fewest bytes `value` takes (1, 2, 4, or 8), or `nil` above ``maxValue``.
    ///
    /// - Parameter value: The value to encode.
    /// - Returns: The byte count, or `nil`.
    @inlinable @inline(__always)
    public func byteCount(of value: UInt64) -> Int? {
        switch value {
        case ..<(1 &<< 6): 1
        case ..<(1 &<< 14): 2
        case ..<(1 &<< 30): 4
        case ...Self.maxValue: 8
        default: nil
        }
    }

    /// The integer at `offset`: see ``IntegerEncoding/decode(_:at:)``.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to read.
    ///   - offset: Where the integer starts, 0 through `bytes.byteCount`.
    /// - Returns: The value and its byte count, or a byte count of 0 if `bytes` ends inside it (never −1: every
    ///   byte sequence is an integer).
    @inlinable @inline(__always)
    public func decode(_ bytes: RawSpan, at offset: Int) -> (value: UInt64, byteCount: Int) {
        guard likely(UInt(bitPattern: offset) < UInt(bitPattern: bytes.byteCount)) else {
            precondition(offset >= 0, "A negative offset")
            return (0, 0)
        }
        // Unsafe: an unchecked load. Safe: `offset` is in bounds (just checked).
        let first = unsafe Load.native(UInt8.self, from: bytes, at: offset)
        let byteCount = 1 &<< Int(first &>> 6)
        guard likely(bytes.byteCount &- offset >= byteCount) else { return (0, 0) }
        // A switch, not one 8-byte load shifted by the length (branch-free, but 10% more instructions per value
        // in `QUIC varints` on 2026-12-06). Unsafe: unchecked loads. Safe: `byteCount` bytes remain from
        // `offset` (just checked).
        let value: UInt64 = switch byteCount {
        case 1: UInt64(first & 0x3F)
        case 2: unsafe UInt64(UInt16(bigEndian: Load.native(UInt16.self, from: bytes, at: offset)) & 0x3FFF)
        case 4: unsafe UInt64(UInt32(bigEndian: Load.native(UInt32.self, from: bytes, at: offset)) & 0x3FFF_FFFF)
        default: unsafe UInt64(bigEndian: Load.native(UInt64.self, from: bytes, at: offset)) & Self.maxValue
        }
        return (value, byteCount)
    }

    /// Stores `value` in `byteCount` bytes (1, 2, 4, or 8, at least ``byteCount(of:)``) at `offset`.
    ///
    /// - Parameters:
    ///   - value: The value to encode.
    ///   - byteCount: The number of bytes: 1, 2, 4, or 8.
    ///   - bytes: The buffer to write into.
    ///   - offset: Where the integer starts.
    @inlinable @inline(__always)
    public func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int) {
        // The length's code (0 through 3: log2 of the byte count) in the top two bits.
        let code = UInt64(byteCount.trailingZeroBitCount)
        switch byteCount {
        case 1: bytes.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: offset, as: UInt8.self)
        case 2: bytes.storeBytes(of: UInt16(truncatingIfNeeded: value | code &<< 14).bigEndian, toByteOffset: offset, as: UInt16.self)
        case 4: bytes.storeBytes(of: UInt32(truncatingIfNeeded: value | code &<< 30).bigEndian, toByteOffset: offset, as: UInt32.self)
        default: bytes.storeBytes(of: (value | code &<< 62).bigEndian, toByteOffset: offset, as: UInt64.self)
        }
    }
}

public extension IntegerEncoding where Self == QUICVarint {
    /// QUIC's variable-length integer: see ``QUICVarint``.
    @inlinable @inline(__always)
    static var quic: QUICVarint { QUICVarint() }
}

// MARK: - Reading

/// The error for a byte count ``IntegerEncoding/decode(_:at:)`` returned that isn't 1 through the bytes left: 0 is
/// ``BytesError/insufficientData``, negative ``BytesError/invalidValue``, and more than the bytes left a
/// conformer's bug, which stops the program rather than read past the span.
///
/// - Parameter byteCount: The byte count `decode` returned.
/// - Returns: The error to throw.
@usableFromInline @inline(never)
func _integerDecodingError(_ byteCount: Int) -> BytesError {
    precondition(byteCount <= 0, "An IntegerEncoding's decode(_:at:) claimed more bytes than remain")
    return byteCount == 0 ? .insufficientData : .invalidValue
}

public extension GenericBytesReader {
    /// Reads an integer stored in `encoding`. Nothing is consumed if it throws.
    ///
    /// ```swift
    /// let remainingLength = try reader.read(.leb128(maxByteCount: 4, requiringMinimal: true))
    /// let streamType = try reader.read(.quic)
    /// ```
    ///
    /// - Parameter encoding: How the integer is stored, such as `.leb128()` or `.quic`.
    /// - Returns: The value.
    /// - Throws: As the encoding's ``IntegerEncoding/decode(_:at:)``: ``BytesError/insufficientData`` if the data
    ///   ends inside the integer, ``BytesError/invalidValue`` if it breaks the encoding's rules.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<E: IntegerEncoding>(_ encoding: E) throws(BytesError) -> UInt64 {
        precondition(_bitOffset == 0, "Reading a variable-length integer requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let (value, byteCount) = encoding.decode(span, at: _byteOffset)
        // One compare: 1 through the bytes left. Checked, not trusted: the conformer may be anyone's.
        guard likely(UInt(bitPattern: byteCount &- 1) < UInt(bitPattern: span.byteCount &- _byteOffset)) else {
            throw _integerDecodingError(byteCount)
        }
        _byteOffset &+= byteCount
        return value
    }

    /// Reads bytes whose count comes first, stored in `encoding`, as a span of the same memory.
    ///
    /// - Parameter encoding: How the count is stored, such as `.leb128(maxByteCount: 4)`.
    /// - Returns: A span of the counted bytes, not including the count.
    /// - Throws: ``BytesError/insufficientData`` if the count or the bytes aren't all there;
    ///   ``BytesError/invalidValue`` if the count breaks the encoding's rules or doesn't fit in an `Int`. Nothing is
    ///   consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<E: IntegerEncoding>(bytesPrefixedBy encoding: E) throws(BytesError) -> RawSpan {
        precondition(_bitOffset == 0, "Reading a section requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let (length, prefixByteCount) = encoding.decode(span, at: _byteOffset)
        guard likely(UInt(bitPattern: prefixByteCount &- 1) < UInt(bitPattern: span.byteCount &- _byteOffset)) else {
            throw _integerDecodingError(prefixByteCount)
        }
        guard let count = Int(exactly: length) else { throw .invalidValue }
        let start = _byteOffset &+ prefixByteCount
        guard likely(span.byteCount &- start >= count) else { throw .insufficientData }
        _byteOffset = start &+ count
        // Unsafe: an unchecked sub-span. Safe: the first guard proved `start <= span.byteCount` (the count's
        // bytes are within the span, whatever the conformer), and the last that `count` bytes follow it.
        return unsafe _bytes(from: start, byteCount: count)
    }

    /// Reads a section whose byte count comes first, stored in `encoding`, as a cursor of its own.
    ///
    /// ```swift
    /// var properties = try reader.read(sectionPrefixedBy: .leb128(maxByteCount: 4))
    /// var payload = try reader.read(sectionPrefixedBy: .quic)
    /// ```
    ///
    /// - Parameter encoding: How the count is stored.
    /// - Returns: A cursor over the section, borrowing the same memory.
    /// - Throws: As ``read(bytesPrefixedBy:)``. Nothing is consumed, not even the count.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<E: IntegerEncoding>(sectionPrefixedBy encoding: E) throws(BytesError) -> Self {
        try Self(read(bytesPrefixedBy: encoding), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
    }

    /// Reads a section whose byte count comes first, stored in `encoding`, and parses it with `body`, which must
    /// read all of it: the nested-element pattern of DER, TLS, and Protocol Buffers without a separate end check.
    ///
    /// ```swift
    /// let key = try reader.read(sectionPrefixedBy: .leb128()) { (message) throws(BytesError) in
    ///     try message.read(.leb128())
    /// }
    /// ```
    ///
    /// Atomic: if `body` throws, or leaves bytes unread, nothing is consumed.
    ///
    /// - Parameters:
    ///   - encoding: How the count is stored.
    ///   - body: Parses the section, given a cursor over it.
    /// - Returns: What `body` returns.
    /// - Throws: As ``read(bytesPrefixedBy:)``; ``BytesError/trailingData`` if `body` leaves
    ///   bytes unread; or whatever `body` throws.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<E: IntegerEncoding, R: ~Copyable>(
        sectionPrefixedBy encoding: E, _ body: (inout Self) throws(BytesError) -> R
    ) throws(BytesError) -> R {
        let start = _byteOffset
        var section = try read(sectionPrefixedBy: encoding)
        do throws(BytesError) {
            let result = try body(&section)
            try section.expectEnd()
            return result
        } catch {
            _byteOffset = start
            throw error
        }
    }

    /// Reads UTF-8 whose byte count comes first, stored in `encoding`, viewing the same memory.
    ///
    /// - Parameter encoding: How the count is stored.
    /// - Returns: A UTF-8 view of the text, not including the count.
    /// - Throws: As ``read(bytesPrefixedBy:)``; ``BytesError/invalidValue`` if the bytes aren't
    ///   valid UTF-8. Nothing is consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<E: IntegerEncoding>(utf8PrefixedBy encoding: E) throws(BytesError) -> UTF8Span {
        let start = _byteOffset
        let bytes = try read(bytesPrefixedBy: encoding)
        guard let text = UTF8Span(validating: bytes) else {
            _byteOffset = start
            throw .invalidValue
        }
        return text
    }
}

// MARK: - Writing

public extension GenericBytesWriter {
    /// Writes `value` in `encoding`, in the fewest bytes it allows.
    ///
    /// ```swift
    /// try writer.write(UInt64(body.byteCount), as: .leb128(maxByteCount: 4))
    /// ```
    ///
    /// - Parameters:
    ///   - value: The value.
    ///   - encoding: How to store it.
    /// - Throws: ``BytesError/invalidValue`` if `encoding` can't store `value` (too large);
    ///   ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<E: IntegerEncoding>(_ value: UInt64, as encoding: E) throws(BytesError) {
        precondition(_bitOffset == 0, "Writing a variable-length integer requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        guard let byteCount = encoding.byteCount(of: value) else { throw .invalidValue }
        // Checked, not trusted: a count of 0 or less would move the cursor back past its start.
        precondition(byteCount > 0, "An IntegerEncoding's byteCount(of:) must be positive")
        guard likely(_bytes.byteCount &- _byteOffset >= byteCount) else { throw .insufficientCapacity }
        encoding.encode(value, byteCount: byteCount, to: &_bytes, at: _byteOffset)
        _byteOffset &+= byteCount
    }

    /// Writes `bytes` preceded by their byte count in `encoding`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to write.
    ///   - encoding: How to store the count.
    /// - Throws: ``BytesError/invalidValue`` if `encoding` can't store the count; ``BytesError/insufficientCapacity``
    ///   if there isn't room. Nothing is written either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<E: IntegerEncoding>(_ bytes: RawSpan, prefixedBy encoding: E) throws(BytesError) {
        precondition(_bitOffset == 0, "Writing a span requires byte alignment: call alignToByte() first")
        let count = UInt64(bytes.byteCount)
        guard let prefixByteCount = encoding.byteCount(of: count) else { throw .invalidValue }
        guard likely(remainingByteCount &- prefixByteCount >= bytes.byteCount) else { throw .insufficientCapacity }
        try write(count, as: encoding)
        try write(bytes)
    }

    /// Writes `text`'s UTF-8 preceded by its byte count in `encoding`.
    ///
    /// - Parameters:
    ///   - text: The text to write.
    ///   - encoding: How to store the count.
    /// - Throws: As ``write(_:prefixedBy:)-(RawSpan,E)``.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<E: IntegerEncoding>(_ text: UTF8Span, prefixedBy encoding: E) throws(BytesError) {
        try write(text.span.bytes, prefixedBy: encoding)
    }

    /// Writes a section whose byte count comes first in `encoding`; `body` writes the section with a writer of its
    /// own.
    ///
    /// The count's length isn't known until the section is written, so this reserves the encoding's
    /// ``IntegerEncoding/maximumByteCount`` for it, and `body` gets the capacity after them. If the count is
    /// shorter, the section is moved down (one `memmove`), leaving stale bytes after the cursor. To avoid the move,
    /// compute the section's size first and write the count with ``write(_:as:)-(_,E)``. Choose
    /// the smallest maximum the format allows (`.leb128(maxByteCount: 4)` for MQTT).
    ///
    /// If this throws, the cursor doesn't move, though bytes after it may have been overwritten.
    ///
    /// - Parameters:
    ///   - encoding: How to store the count.
    ///   - body: Writes the section with a writer over the free bytes after the reserved count.
    /// - Returns: What `body` returns.
    /// - Throws: ``BytesError/insufficientCapacity`` if fewer than `encoding.maximumByteCount` bytes are free;
    ///   ``BytesError/invalidValue`` if `encoding` can't store the section's length; or whatever `body` throws.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<E: IntegerEncoding, R: ~Copyable>(
        sectionPrefixedBy encoding: E, _ body: (inout Self) throws(BytesError) -> R
    ) throws(BytesError) -> R {
        precondition(_bitOffset == 0, "Writing a section requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let reserved = encoding.maximumByteCount
        // Checked, not trusted (the conformer may be anyone's); constants in specialized code, so these fold.
        precondition(reserved > 0, "An IntegerEncoding's maximumByteCount must be positive")
        guard likely(_bytes.byteCount &- _byteOffset >= reserved) else { throw .insufficientCapacity }
        let prefixOffset = _byteOffset
        var written = 0
        let result = try _writeSection(from: prefixOffset &+ reserved, written: &written, body)
        guard let prefixByteCount = encoding.byteCount(of: UInt64(written)) else { throw .invalidValue }
        precondition(prefixByteCount > 0 && prefixByteCount <= reserved, "An IntegerEncoding's byteCount(of:) exceeds its maximumByteCount")
        if prefixByteCount < reserved, written > 0 {
            let source = prefixOffset &+ reserved
            let destination = prefixOffset &+ prefixByteCount
            // Unsafe: a move through a pointer (the standard library has no safe `memmove` within a span). Safe:
            // the section's `written` bytes are at `source` in the buffer (the body wrote them there), and
            // `destination` is below `source`; `copyMemory` allows the overlap.
            _bytes.withUnsafeMutableBytes { buffer in
                let base = buffer.baseAddress!
                unsafe (base + destination).copyMemory(from: base + source, byteCount: written)
            }
        }
        encoding.encode(UInt64(written), byteCount: prefixByteCount, to: &_bytes, at: prefixOffset)
        _byteOffset = prefixOffset &+ prefixByteCount &+ written
        return result
    }
}
