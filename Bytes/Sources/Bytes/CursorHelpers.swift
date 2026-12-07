// Cursor helpers for the parts of a format around its fields: errors located in a whole file, checksummed regions,
// reads that wait for the rest of a stream, magic numbers that may not have arrived, alignment to a multiple, and
// switching between byte-aligned cursor modes.

// MARK: - Restoring a cursor

extension GenericBytesReader {
    /// Makes this the cursor at `start` in `span`, read in `bitOrder`: the catch path of a read that handed
    /// `&self` to code it doesn't control (a closure, a hand-written `init(parsing:)`).
    ///
    /// That code may have replaced the cursor, with one of its sections say, so restoring the offsets alone could
    /// leave them past a shorter span's end, breaking the invariant unchecked loads rely on. Rebuilding from the
    /// saved span keeps it; it costs nothing on the success path, where the saved values are just registers.
    ///
    /// - Parameters:
    ///   - span: This cursor's ``span`` before the call.
    ///   - bitOrder: Its ``bitOrder``.
    ///   - start: Its position: within `span`.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy span)
    mutating func _restore(_ span: RawSpan, bitOrder: BitOrder, at start: Position) {
        self = Self(span, byteOffset: start.byteOffset, bitOffset: start.bitOffset, bitOrder: bitOrder)
    }
}

// MARK: - Locations, regions, and checksums

public extension GenericBytesReader {
    /// `error` at the cursor's offset in `root`, the memory its ``span`` is part of: a section's error reported at
    /// its offset in the whole file, not in the section.
    ///
    /// ```swift
    /// do {
    ///     var entry = try directory.readSection(byteCount: entryLength)
    ///     try parseEntry(&entry)
    /// } catch {
    ///     throw entry.located(error, in: file)   // the offset in `file`
    /// }
    /// ```
    ///
    /// The offset is the distance from `root`'s first byte to this cursor's, by address: computed only on the
    /// error path. A section read that failed atomically left the cursor at the section's start, so the
    /// location is the start of what failed. An empty ``span`` or `root` may have no address; the error is
    /// then located in this cursor, as ``located(_:)`` does.
    ///
    /// - Parameters:
    ///   - error: The error a read threw.
    ///   - root: The memory this cursor's span lies in.
    /// - Returns: `error` with the cursor's byte offset in `root`.
    /// - Precondition: This cursor's span lies inside `root`.
    @export(implementation)
    func located(_ error: BytesError, in root: RawSpan) -> LocatedBytesError {
        // Unsafe: the spans' addresses. Safe: as integers, only their difference is used, never the memory.
        let base = span.withUnsafeBytes { unsafe $0.baseAddress.map { Int(bitPattern: $0) } }
        let rootBase = root.withUnsafeBytes { unsafe $0.baseAddress.map { Int(bitPattern: $0) } }
        guard let base, let rootBase else { return located(error) }
        let distance = base &- rootBase
        guard distance >= 0 && distance <= root.byteCount &- span.byteCount else {
            // An empty span's address can be anywhere (an empty array's is shared storage).
            precondition(span.byteCount == 0, "A cursor whose span isn't inside root")
            return located(error)
        }
        return LocatedBytesError(error, byteOffset: distance &+ _byteOffset)
    }

    /// The bytes read since `start`, borrowing the same memory: a header's bytes for its checksum, or the
    /// signed part of a certificate, after reading their fields.
    ///
    /// ```swift
    /// let start = reader.position
    /// let header = try reader.read(Header.self)
    /// let crc = try reader.read(Byte4.self, .littleEndian)
    /// guard CRC32.checksum(reader.bytes(since: start)) == crc else { … }   // includes the CRC's 4 bytes
    /// ```
    ///
    /// `start` must come from this cursor's ``position``: a section's positions count from the section's
    /// start, which a precondition can't tell from this cursor's.
    ///
    /// - Parameter start: A position from this cursor, at or before the current one.
    /// - Returns: The bytes from `start` up to the cursor.
    /// - Precondition: The cursor and `start` are byte-aligned, and `start` is at or before the cursor.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    func bytes(since start: Position) -> RawSpan {
        precondition(_bitOffset == 0 && start.bitOffset == 0, "Bytes since a position require byte alignment")
        precondition(UInt(bitPattern: start.byteOffset) <= UInt(bitPattern: _byteOffset), "A position after the cursor")
        // Unsafe: an unchecked sub-span. Safe: `0 <= start.byteOffset <= _byteOffset <= span.byteCount` (the
        // precondition, as an unsigned compare, and the cursor's invariant).
        return unsafe _bytes(from: start.byteOffset, byteCount: _byteOffset &- start.byteOffset)
    }

    /// Checks the checksum of the bytes read since `start` against `expected`, a value read from the data.
    ///
    /// ```swift
    /// let start = reader.position
    /// let flags = try reader.read(Byte2.self, .littleEndian)
    /// // The CRC follows the bytes it covers: peeked, so they end where it starts, then skipped.
    /// try reader.expectChecksum(CRC32.self, since: start, equals: reader.peek(Byte4.self, .littleEndian))
    /// try reader.skip(byteCount: 4)
    /// ```
    ///
    /// For checksums stored after their bytes: call it with the cursor where the checksum starts, as above (read
    /// first, the checksum would cover its own bytes). Where the format stores the checksum before them, or checksums a
    /// changed copy of them (tar counts its checksum field as spaces), compute it from ``bytes(since:)``.
    ///
    /// - Parameters:
    ///   - type: The checksum, such as `CRC32.self`.
    ///   - start: A position from this cursor, at or before the current one.
    ///   - expected: The checksum the data states.
    /// - Throws: ``BytesError/checksumMismatch`` if the checksum differs. The cursor doesn't move.
    /// - Precondition: As ``bytes(since:)``.
    @export(implementation) @inline(__always)
    func expectChecksum<C: RunningChecksum>(_ type: C.Type, since start: Position, equals expected: C.Value) throws(BytesError) {
        guard C.checksum(bytes(since: start)) == expected else { throw .checksumMismatch }
    }
}

// MARK: - Streams whose input arrives in pieces

public extension GenericBytesReader {
    /// Runs `body`'s reads if the data for them is all there: `nil` if any read needs more, the cursor moved
    /// back to where it was. A streaming parser reads a message's header this way, and waits for more input
    /// when it returns `nil`.
    ///
    /// ```swift
    /// guard let (type, length) = try reader.ifComplete({ (reader) throws(BytesError) in
    ///     (try reader.read(Byte.self), try reader.read(.leb128(maxByteCount: 4)))
    /// }) else { return .needMoreInput }
    /// guard var body = try reader.readSectionIfComplete(byteCount: Int(length)) else { … }
    /// ```
    ///
    /// Only for reads on the stream's own cursor. Reads inside a section also throw
    /// ``BytesError/insufficientData`` at the section's end, which more input can't fix: read the section with
    /// ``readSectionIfComplete(byteCount:)``, then its fields with ordinary reads.
    ///
    /// - Parameter body: Reads from this cursor.
    /// - Returns: What `body` returns, or `nil` if it threw ``BytesError/insufficientData``.
    /// - Throws: Any other error `body` throws, the cursor moved back to where it was.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func ifComplete<R>(_ body: (inout Self) throws(BytesError) -> R) throws(BytesError) -> R? {
        let start = position, span = span, bitOrder = bitOrder
        do throws(BytesError) {
            return try body(&self)
        } catch {
            // Not `rewind(to:)`: `body` may have moved the cursor before `start` (a seek), or replaced it.
            _restore(span, bitOrder: bitOrder, at: start)
            guard error == .insufficientData else { throw error }
            return nil
        }
    }

    /// The next `byteCount` bytes as a section, if they're all there: `nil`, consuming nothing, if they
    /// aren't yet. A stream's message body whose length its header gave. Requires byte alignment.
    ///
    /// ```swift
    /// guard var body = try reader.readSectionIfComplete(byteCount: length) else { return .needMoreInput }
    /// ```
    ///
    /// - Parameter byteCount: The section's length.
    /// - Returns: A cursor over the section, borrowing the same memory, or `nil` if it isn't all there.
    /// - Throws: ``BytesError/invalidValue`` if `byteCount` is negative (a length computed from the data).
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func readSectionIfComplete(byteCount: Int) throws(BytesError) -> Self? {
        precondition(_bitOffset == 0, "Reading a section requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        guard byteCount >= 0 else { throw .invalidValue }
        guard likely(byteCount <= span.byteCount &- _byteOffset) else { return nil }
        let start = _byteOffset
        _byteOffset = start &+ byteCount
        // Unsafe: an unchecked sub-span. Safe: `0 <= byteCount <= span.byteCount - start`, checked above.
        return Self(unsafe _bytes(from: start, byteCount: byteCount), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
    }

    /// Consumes `expected` if it comes next: `true` when it's there, `false` (consuming nothing) when the data
    /// ends before all of it arrives and the bytes there so far agree. A format's magic number at the start of
    /// a stream, checked as soon as its first bytes arrive.
    ///
    /// ```swift
    /// guard try reader.expectIfComplete(0xFD_37_7A_58_5A_00 as Byte6) else { return .needMoreInput }   // xz
    /// ```
    ///
    /// - Parameters:
    ///   - expected: The bytes that must come next.
    ///   - mask: The bits to compare, or `nil` for all of them.
    /// - Returns: `true` if `expected` was there and consumed; `false` if the data ends first.
    /// - Throws: ``BytesError/mismatch`` if a byte present differs where `mask` is set, as ``expect(_:)-(T)`` does.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func expectIfComplete<T: ByteGroup>(_ expected: T, mask: T? = nil) throws(BytesError) -> Bool {
        precondition(_bitOffset == 0, "Expecting bytes requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let available = span.byteCount &- _byteOffset
        guard likely(available >= T.byteCount) else {
            try Self._expectPrefix(expected, mask: mask, in: span, at: _byteOffset, count: available)
            return false
        }
        // Unsafe: an unchecked load. Safe: `T.byteCount` bytes remain (just checked).
        let value = unsafe Load.group(T.self, from: span, at: _byteOffset)
        guard mask.map({ value.matches(expected, mask: $0) }) ?? (value == expected) else { throw .mismatch }
        _byteOffset &+= T.byteCount
        return true
    }

    /// Throws ``BytesError/mismatch`` if the `count` bytes at `offset` differ from `expected`'s first bytes.
    @export(implementation) @inline(never)
    internal static func _expectPrefix<T: ByteGroup>(
        _ expected: T, mask: T?, in span: RawSpan, at offset: Int, count: Int
    ) throws(BytesError) {
        for index in 0..<count {
            let difference = span.load(fromByteOffset: offset &+ index, as: UInt8.self) ^ expected[index]
            if difference & (mask?[index] ?? 0xFF) != 0 { throw .mismatch }
        }
    }
}

// MARK: - Alignment

public extension GenericBytesReader {
    /// Skips to the next offset that is a multiple of `alignment` counted from `origin`: the padding after a
    /// record in formats that align records (PCAPNG's options, cpio's names and data). Skips nothing if the
    /// cursor is already there.
    ///
    /// ```swift
    /// try reader.skip(toMultipleOf: 4)                                  // offsets in this cursor's span
    /// try chunk.skip(toMultipleOf: 4, relativeTo: -chunkStreamOffset)   // offsets in the whole stream
    /// ```
    ///
    /// Offsets count from the start of this cursor's ``span``, which for a section is the section's start.
    /// When the format aligns to offsets in a larger stream, pass where the stream starts relative to the span:
    /// the negative of the span's offset in the stream.
    ///
    /// - Parameters:
    ///   - alignment: A power of two.
    ///   - origin: The offset in ``span`` that alignment counts from; 0 by default.
    /// - Throws: ``BytesError/insufficientData`` if the padding runs past the end. Nothing is consumed.
    /// - Precondition: `alignment` is a power of two, and the cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func skip(toMultipleOf alignment: Int, relativeTo origin: Int = 0) throws(BytesError) {
        precondition(alignment > 0 && alignment & (alignment &- 1) == 0, "An alignment that isn't a power of two")
        precondition(_bitOffset == 0, "Aligning requires byte alignment: call alignToByte() first")
        // `(origin - offset) mod alignment`, in two's complement: the distance up to the next multiple.
        try skip(byteCount: (origin &- _byteOffset) & (alignment &- 1))
    }
}

public extension GenericBytesReader where Mode: ByteAlignedCursorMode {
    /// A cursor of this mode at `reader`'s position: an ``AlignedBytesReader`` that has read a format's byte
    /// order becomes a ``BigEndianBytesReader`` or ``LittleEndianBytesReader`` for the rest, or the reverse.
    ///
    /// ```swift
    /// var reader = AlignedBytesReader(file)
    /// try reader.expect(0x7F_45_4C_46 as Byte4)   // ELF
    /// _ = try reader.read(Byte.self)
    /// if try reader.read(Byte.self) == 2 {
    ///     var bigEndian = BigEndianBytesReader(reader)
    ///     …
    /// }
    /// ```
    ///
    /// Byte-aligned modes have the same state, so nothing is checked.
    ///
    /// - Parameter reader: The cursor to continue from.
    @export(implementation) @inline(__always)
    @_lifetime(copy reader)
    init<Other: ByteAlignedCursorMode>(_ reader: consuming GenericBytesReader<Other>) {
        self.init(reader.span, byteOffset: reader._byteOffset, bitOffset: 0, bitOrder: reader.bitOrder)
    }
}
