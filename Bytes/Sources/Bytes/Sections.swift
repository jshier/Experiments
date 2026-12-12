// Variable-size parts of a format: variable-length integers, sections whose length comes first, and
// strings. Reads are atomic (a read that throws consumes nothing), so a streaming parser can tell "not
// enough data yet" (`insufficientData`) from "malformed" (`invalidValue`, `trailingData`) and retry later.

// MARK: - Sections

public extension GenericBytesReader {
    /// Reads the next `byteCount` bytes as a cursor of their own, with the same bit order: a section to parse
    /// separately, such as a record, a message body, or a list.
    ///
    /// Parsing a section with its own cursor bounds every read in it to the section, and when its length is a
    /// constant the optimizer can see, lets it drop the bounds checks of reads inside it. Call
    /// ``expectEnd()`` on the section if it must be fully consumed.
    ///
    /// - Parameter byteCount: The section's length in bytes.
    /// - Returns: A cursor over the section, borrowing the same memory.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain; ``BytesError/invalidValue`` if
    ///   `byteCount` is negative (a length computed from the data, such as a block's length less its header).
    ///   Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func readSection(byteCount: Int) throws(BytesError) -> Self {
        try Self(read(byteCount: byteCount), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
    }

    /// Reads a section whose byte count comes first, as a `L` in `byteOrder`.
    ///
    /// ```swift
    /// var record = try reader.read(sectionPrefixedBy: Byte2.self, .bigEndian)
    /// // A length that counts its own 4 bytes, as in Apple Archive's extended-attribute entries:
    /// var entry = try reader.read(sectionPrefixedBy: Byte4.self, .littleEndian, includingPrefix: true)
    /// ```
    ///
    /// - Parameters:
    ///   - lengthType: The byte group the length is stored as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the length.
    ///   - includingPrefix: Whether the length counts its own `L.byteCount` bytes as well as the section's.
    /// - Returns: A cursor over the section, borrowing the same memory, not including the length.
    /// - Throws: ``BytesError/insufficientData`` if the length or the section isn't all there;
    ///   ``BytesError/invalidValue`` if the length doesn't fit in an `Int`, or is less than `L.byteCount` when
    ///   `includingPrefix`. Nothing is consumed, not even the length.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<L: ByteGroup>(
        sectionPrefixedBy lengthType: L.Type, _ byteOrder: ByteOrder, includingPrefix: Bool = false
    ) throws(BytesError) -> Self {
        try Self(
            read(bytesPrefixedBy: L.self, byteOrder, includingPrefix: includingPrefix),
            byteOffset: 0, bitOffset: 0, bitOrder: bitOrder
        )
    }

    /// Reads bytes whose count comes first, as a `L` in `byteOrder`, as a span of the same memory.
    ///
    /// - Parameters:
    ///   - lengthType: The byte group the count is stored as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the count.
    ///   - includingPrefix: Whether the count includes its own `L.byteCount` bytes as well as the bytes after
    ///     it. A constant `false` costs nothing.
    /// - Returns: A span of the counted bytes, not including the count.
    /// - Throws: ``BytesError/insufficientData`` if the count or the bytes aren't all there;
    ///   ``BytesError/invalidValue`` if the count doesn't fit in an `Int`, or is less than `L.byteCount` when
    ///   `includingPrefix`. Nothing is consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<L: ByteGroup>(
        bytesPrefixedBy lengthType: L.Type, _ byteOrder: ByteOrder, includingPrefix: Bool = false
    ) throws(BytesError) -> RawSpan {
        precondition(_bitOffset == 0, "Reading a section requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let length = try peek(L.self, byteOrder)
        guard var count = Int(exactly: length) else { throw .invalidValue }
        if includingPrefix {
            guard count >= L.byteCount else { throw .invalidValue }
            count &-= L.byteCount
        }
        let start = _byteOffset &+ L.byteCount
        guard likely(span.byteCount &- start >= count) else { throw .insufficientData }
        _byteOffset = start &+ count
        // One length check: `read(byteCount:)` checked again, and its checked `extracting` a third time (zip
        // directories with `read(sectionPrefixedBy:)` measured 0.7% more instructions than a hand-written
        // check). Unsafe: an unchecked sub-span. Safe: `peek` proved `start <= span.byteCount`, and the guard
        // that `count` bytes follow.
        return unsafe _bytes(from: start, byteCount: count)
    }

    /// Reads a section whose byte count comes first, as a `L` in `byteOrder`, if it's all there: `nil` if
    /// the length or the bytes it counts aren't (or the count doesn't fit in an `Int`), consuming nothing.
    /// For formats that tolerate a truncated last record, such as zip's extra fields, without `try?`.
    /// Requires byte alignment.
    ///
    /// ```swift
    /// while extra.remainingByteCount >= 4 {
    ///     let id = try extra.read(Byte2.self, .littleEndian)
    ///     guard var field = extra.readSectionIfComplete(prefixedBy: Byte2.self, .littleEndian) else { break }
    ///     …
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - lengthType: The byte group the length is stored as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the length.
    /// - Returns: A cursor over the section, borrowing the same memory, or `nil` if it isn't all there (including
    ///   a length beyond `Int`, which no input satisfies; ``readSectionIfComplete(byteCount:)`` throws
    ///   ``BytesError/invalidValue`` for one, for a stream that must tell "wait" from "malformed").
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func readSectionIfComplete<L: ByteGroup>(prefixedBy lengthType: L.Type, _ byteOrder: ByteOrder) -> Self? {
        precondition(_bitOffset == 0, "Reading a section requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        guard likely(span.byteCount &- _byteOffset >= L.byteCount) else { return nil }
        // Unsafe: an unchecked load. Safe: `L.byteCount` bytes are there (just checked).
        let length = unsafe Load.group(L.self, from: span, at: _byteOffset)
        guard let count = Int(exactly: length.integer(byteOrder)) else { return nil }
        let start = _byteOffset &+ L.byteCount
        guard likely(span.byteCount &- start >= count) else { return nil }
        _byteOffset = start &+ count
        // Unsafe: an unchecked sub-span. Safe: `start + count <= span.byteCount`, checked above.
        return Self(unsafe _bytes(from: start, byteCount: count), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
    }

    /// Calls `body` with each tag-length-value record's tag and a cursor over its value, until fewer bytes
    /// remain than a tag and a length: zip extra fields, TLS extensions, BLE advertising data.
    ///
    /// ```swift
    /// try extra.forEachRecord(tag: Byte2.self, length: Byte2.self, .littleEndian) { (id, field) throws(BytesError) in
    ///     if id == 0x5455 { … }   // an extended timestamp
    /// }
    /// ```
    ///
    /// Each record is all or nothing: if one's value isn't all there, or `body` throws on it, the cursor is
    /// left at the start of that record (earlier records stay consumed). Trailing bytes too few for a
    /// record's tag and length are left unread, as `forEach` leaves a partial value.
    ///
    /// Formats whose readers tolerate a list cut short, such as zip's extra fields (Info-ZIP ends the list at a field
    /// that isn't all there), pass `stoppingAtIncompleteRecord: true`: then a record whose value isn't all there
    /// ends the loop quietly instead, the cursor left at that record's start.
    ///
    /// Formats that pad each value to a multiple of some size, after a length that doesn't count the padding,
    /// pass that size as `alignment`: PCAPNG's options (4), RIFF's chunks (2). The cursor `body` gets covers
    /// the value only; the padding is skipped, unchecked.
    ///
    /// ```swift
    /// try options.forEachRecord(tag: Byte2.self, length: Byte2.self, .littleEndian, paddedTo: 4) { (code, value) throws(BytesError) in
    ///     …
    /// }
    /// ```
    ///
    /// Annotate the closure's error type, as in the example: an unannotated closure that throws is inferred
    /// to throw `any Error`, which doesn't convert.
    ///
    /// - Parameters:
    ///   - tagType: The byte group each tag is stored as, such as `Byte2.self`.
    ///   - lengthType: The byte group each length is stored as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the tags and lengths.
    ///   - alignment: The multiple each value is padded to, a power of two: 1 (the default) for no padding.
    ///   - stoppingAtIncompleteRecord: Whether a record whose value or padding isn't all there ends the loop (the
    ///     cursor at its start) rather than throwing ``BytesError/insufficientData``.
    ///   - body: Called with each record's tag and a cursor over its value.
    /// - Throws: ``BytesError/insufficientData`` if a record's value or its padding isn't all there (unless
    ///   `stoppingAtIncompleteRecord`); ``BytesError/invalidValue`` if its length doesn't fit in an `Int`, even
    ///   padded; or whatever `body` throws.
    /// - Precondition: `alignment` is a power of two, and the cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func forEachRecord<Tag: ByteGroup, Length: ByteGroup>(
        tag tagType: Tag.Type, length lengthType: Length.Type, _ byteOrder: ByteOrder, paddedTo alignment: Int = 1,
        stoppingAtIncompleteRecord: Bool = false, _ body: (Tag.Integer, inout Self) throws(BytesError) -> Void
    ) throws(BytesError) {
        precondition(_bitOffset == 0, "Reading records requires byte alignment: call alignToByte() first")
        precondition(alignment > 0 && alignment & (alignment &- 1) == 0, "The alignment must be a power of two")
        let headerByteCount = Tag.byteCount &+ Length.byteCount
        // No closures (`atomically`) inside: the loop keeps the cursor in registers.
        while true {
            _assumeInvariant()
            let recordStart = _byteOffset
            guard span.byteCount &- recordStart >= headerByteCount else { return }
            // Unsafe: unchecked loads. Safe: `headerByteCount` bytes are there (just checked).
            let tag = unsafe Load.group(Tag.self, from: span, at: recordStart).integer(byteOrder)
            let length = unsafe Load.group(Length.self, from: span, at: recordStart &+ Tag.byteCount).integer(byteOrder)
            guard let count = Int(exactly: length) else { throw .invalidValue }
            // With the default alignment of 1 this is `count`, and the padding checks fold away.
            let paddedCount = (count &+ (alignment &- 1)) & ~(alignment &- 1)
            guard paddedCount >= count else { throw .invalidValue } // Wrapped: a length near `Int.max`.
            let start = recordStart &+ headerByteCount
            guard likely(span.byteCount &- start >= paddedCount) else {
                // The cursor is still at the record's start. (Usually a literal: the test folds.)
                if stoppingAtIncompleteRecord { return }
                throw .insufficientData
            }
            _byteOffset = start &+ paddedCount
            // Unsafe: an unchecked sub-span. Safe: `start + count <= start + paddedCount <= span.byteCount`, checked above.
            var value = Self(unsafe _bytes(from: start, byteCount: count), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
            do throws(BytesError) {
                try body(tag, &value)
            } catch {
                _byteOffset = recordStart
                throw error
            }
        }
    }

    /// Calls `body` with a cursor over each length-prefixed record, until fewer bytes remain than a length: a
    /// list of records with no tag, such as Apple Archive's extended attributes, whose lengths count themselves.
    ///
    /// ```swift
    /// try blob.forEachRecord(prefixedBy: Byte4.self, .littleEndian, includingPrefix: true) { (entry) throws(BytesError) in
    ///     let name = try entry.read(utf8TerminatedBy: 0)
    ///     let value = entry.readRemainingBytes()
    ///     …
    /// }
    /// ```
    ///
    /// Each record is all or nothing, as in ``forEachRecord(tag:length:_:paddedTo:stoppingAtIncompleteRecord:_:)``: if one isn't all there,
    /// or `body` throws on it, the cursor is left at its start. Trailing bytes too few for a length are left
    /// unread: check with ``expectEnd()``.
    ///
    /// - Parameters:
    ///   - lengthType: The byte group each length is stored as, such as `Byte4.self`.
    ///   - byteOrder: The byte order of the lengths.
    ///   - includingPrefix: Whether each length counts its own `L.byteCount` bytes as well as the record's.
    ///   - body: Called with a cursor over each record, not including its length.
    /// - Throws: ``BytesError/insufficientData`` if a record isn't all there; ``BytesError/invalidValue`` if a
    ///   length doesn't fit in an `Int`, or is less than `L.byteCount` when `includingPrefix`; or whatever `body`
    ///   throws.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func forEachRecord<L: ByteGroup>(
        prefixedBy lengthType: L.Type, _ byteOrder: ByteOrder, includingPrefix: Bool = false,
        _ body: (inout Self) throws(BytesError) -> Void
    ) throws(BytesError) {
        precondition(_bitOffset == 0, "Reading records requires byte alignment: call alignToByte() first")
        while true {
            _assumeInvariant()
            let recordStart = _byteOffset
            guard span.byteCount &- recordStart >= L.byteCount else { return }
            // Unsafe: an unchecked load. Safe: `L.byteCount` bytes are there (just checked).
            let length = unsafe Load.group(L.self, from: span, at: recordStart).integer(byteOrder)
            guard var count = Int(exactly: length) else { throw .invalidValue }
            if includingPrefix {
                guard count >= L.byteCount else { throw .invalidValue }
                count &-= L.byteCount
            }
            let start = recordStart &+ L.byteCount
            guard likely(span.byteCount &- start >= count) else { throw .insufficientData }
            _byteOffset = start &+ count
            // Unsafe: an unchecked sub-span. Safe: `0 <= count <= span.byteCount - start`, checked above.
            var record = Self(unsafe _bytes(from: start, byteCount: count), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)
            do throws(BytesError) {
                try body(&record)
            } catch {
                _byteOffset = recordStart
                throw error
            }
        }
    }

    /// Checks that every byte has been read (see ``isAtEnd``): for checking that a section was fully consumed.
    ///
    /// - Throws: ``BytesError/trailingData`` if any remain.
    @export(implementation) @inline(__always)
    func expectEnd() throws(BytesError) {
        guard likely(_byteOffset == span.byteCount) else { throw .trailingData }
    }
}

// MARK: - Strings

public extension GenericBytesReader {
    /// Reads the next `byteCount` bytes as validated UTF-8, viewing the same memory. Convert to a `String`
    /// with `String(copying:)` when you need to keep it.
    ///
    /// - Parameter byteCount: The length of the text in bytes.
    /// - Returns: A UTF-8 view of the bytes.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain; ``BytesError/invalidValue`` if they
    ///   aren't valid UTF-8, or `byteCount` is negative. Nothing is consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read(utf8ByteCount byteCount: Int) throws(BytesError) -> UTF8Span {
        let start = _byteOffset
        let bytes = try read(byteCount: byteCount)
        guard let text = UTF8Span(validating: bytes) else {
            _byteOffset = start
            throw .invalidValue
        }
        return text
    }

    /// Reads the next `byteCount` bytes as validated UTF-8 in which no byte matches `excluded`, viewing
    /// the same memory. ASCII text is checked for both in one pass, 16 bytes at a time (see
    /// `UTF8Span(validating:excluding:)`).
    ///
    /// - Parameters:
    ///   - byteCount: The length of the text in bytes.
    ///   - excluded: Given 16 bytes at a time, matches the bytes that aren't allowed.
    /// - Returns: A UTF-8 view of the bytes.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain; ``BytesError/invalidValue`` if they
    ///   aren't valid UTF-8, one matches `excluded`, or `byteCount` is negative. Nothing is consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read(utf8ByteCount byteCount: Int, excluding excluded: (ByteLanes) -> ByteMatches) throws(BytesError) -> UTF8Span {
        let start = _byteOffset
        let bytes = try read(byteCount: byteCount)
        guard let text = UTF8Span(validating: bytes, excluding: excluded) else {
            _byteOffset = start
            throw .invalidValue
        }
        return text
    }

    /// Reads UTF-8 whose byte count comes first, as a `L` in `byteOrder`, viewing the same memory.
    ///
    /// ```swift
    /// let topic = try reader.read(utf8PrefixedBy: Byte2.self, .bigEndian) // an MQTT string
    /// ```
    ///
    /// - Parameters:
    ///   - lengthType: The byte group the count is stored as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the count.
    /// - Returns: A UTF-8 view of the text, not including the count.
    /// - Throws: ``BytesError/insufficientData`` if the count or the bytes aren't all there;
    ///   ``BytesError/invalidValue`` if the count doesn't fit in an `Int` or the bytes aren't valid UTF-8.
    ///   Nothing is consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<L: ByteGroup>(utf8PrefixedBy lengthType: L.Type, _ byteOrder: ByteOrder) throws(BytesError) -> UTF8Span {
        let start = _byteOffset
        let bytes = try read(bytesPrefixedBy: L.self, byteOrder)
        guard let text = UTF8Span(validating: bytes) else {
            _byteOffset = start
            throw .invalidValue
        }
        return text
    }

    /// Reads UTF-8 whose byte count comes first, as a `L` in `byteOrder`, in which no byte matches
    /// `excluded`, viewing the same memory. ASCII text is checked for both in one pass, 16 bytes at a time
    /// (see `UTF8Span(validating:excluding:)`).
    ///
    /// ```swift
    /// let name = try reader.read(utf8PrefixedBy: Byte2.self, .bigEndian, excluding: { $0.matching(0) })
    /// ```
    ///
    /// - Parameters:
    ///   - lengthType: The byte group the count is stored as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the count.
    ///   - excluded: Given 16 bytes at a time, matches the bytes that aren't allowed.
    /// - Returns: A UTF-8 view of the text, not including the count.
    /// - Throws: ``BytesError/insufficientData`` if the count or the bytes aren't all there;
    ///   ``BytesError/invalidValue`` if the count doesn't fit in an `Int`, the bytes aren't valid UTF-8, or one
    ///   matches `excluded`. Nothing is consumed.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read<L: ByteGroup>(
        utf8PrefixedBy lengthType: L.Type, _ byteOrder: ByteOrder, excluding excluded: (ByteLanes) -> ByteMatches
    ) throws(BytesError) -> UTF8Span {
        let start = _byteOffset
        let bytes = try read(bytesPrefixedBy: L.self, byteOrder)
        guard let text = UTF8Span(validating: bytes, excluding: excluded) else {
            _byteOffset = start
            throw .invalidValue
        }
        return text
    }

    /// Reads the bytes before the next `terminator`, viewing the same memory, and consumes the terminator
    /// too: a C string's bytes (`terminatedBy: 0`), a line (`terminatedBy: 0x0A`).
    ///
    /// ```swift
    /// let name = try reader.read(bytesTerminatedBy: 0)
    /// ```
    ///
    /// Finds the terminator 16 bytes at a time (`RawSpan.firstByteOffset(where:)`). With a `maxByteCount`, it
    /// looks no further than that many bytes and the terminator: a name a format limits, in a stream that
    /// would otherwise be scanned to its end for a terminator that isn't there.
    ///
    /// - Parameters:
    ///   - terminator: The byte that ends the bytes.
    ///   - maxByteCount: The most bytes before the terminator, 0 or more; no limit by default.
    /// - Returns: A span of the bytes, not including the terminator.
    /// - Throws: ``BytesError/insufficientData`` if the data ends before a terminator;
    ///   ``BytesError/invalidValue`` if more than `maxByteCount` bytes precede it (more data can't fix that).
    ///   Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned, and `maxByteCount` isn't negative.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read(bytesTerminatedBy terminator: UInt8, maxByteCount: Int = .max) throws(BytesError) -> RawSpan {
        precondition(_bitOffset == 0, "Reading a span requires byte alignment: call alignToByte() first")
        precondition(maxByteCount >= 0, "A negative maximum")
        _assumeInvariant()
        let start = _byteOffset
        let remaining = span.byteCount &- start
        // The bytes allowed and the terminator, or all that remain: `maxByteCount + 1` can't overflow when it's
        // below `remaining`.
        let window = maxByteCount < remaining ? maxByteCount &+ 1 : remaining
        // Unsafe: an unchecked sub-span. Safe: `start + window <= span.byteCount` (the invariant and `window`).
        let rest = unsafe _bytes(from: start, byteCount: window)
        guard let length = rest.firstByteOffset(where: { $0.matching(terminator) }) else {
            throw window < remaining ? .invalidValue : .insufficientData
        }
        _byteOffset = start &+ length &+ 1
        // Unsafe: an unchecked sub-span. Safe: `length < rest.byteCount`: it's the offset of a byte in `rest`.
        return unsafe rest.extracting(unchecked: 0..<length)
    }

    /// Reads UTF-8 before the next `terminator`, viewing the same memory, and consumes the terminator too: a
    /// C string (`terminatedBy: 0`), as ELF's section names and PE's resource names are stored.
    ///
    /// ```swift
    /// let name = try reader.read(utf8TerminatedBy: 0)
    /// let label = try reader.read(utf8TerminatedBy: 0, maxByteCount: 255)
    /// ```
    ///
    /// One scan finds the terminator or the first byte that isn't ASCII, whichever comes first: ASCII text,
    /// the usual case, is then known valid without a second pass. Text with other characters is validated in
    /// full after the terminator is found.
    ///
    /// - Parameters:
    ///   - terminator: The byte that ends the text.
    ///   - maxByteCount: The most bytes before the terminator, 0 or more; no limit by default.
    /// - Returns: A UTF-8 view of the text, not including the terminator.
    /// - Throws: ``BytesError/insufficientData`` if the data ends before a terminator;
    ///   ``BytesError/invalidValue`` if the bytes before it aren't valid UTF-8, or more than `maxByteCount`
    ///   precede it. Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned, and `maxByteCount` isn't negative.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read(utf8TerminatedBy terminator: UInt8, maxByteCount: Int = .max) throws(BytesError) -> UTF8Span {
        precondition(_bitOffset == 0, "Reading a span requires byte alignment: call alignToByte() first")
        precondition(maxByteCount >= 0, "A negative maximum")
        _assumeInvariant()
        let start = _byteOffset
        let remaining = span.byteCount &- start
        let window = maxByteCount < remaining ? maxByteCount &+ 1 : remaining // As in `read(bytesTerminatedBy:)`.
        // Unsafe: an unchecked sub-span. Safe: `start + window <= span.byteCount` (the invariant and `window`).
        let rest = unsafe _bytes(from: start, byteCount: window)
        let ending = window < remaining ? BytesError.invalidValue : .insufficientData
        guard let first = rest.firstByteOffset(where: { $0.matching(terminator) | $0.nonASCII }) else { throw ending }
        if likely(rest.load(fromByteOffset: first, as: UInt8.self) == terminator) {
            // The offset from `first`, not the result's count: the standard library's initializer is a call, and
            // the next read waited on it (22.8 µs against 18.4 for 64 KB of names, 2026-12-06).
            _byteOffset = start &+ first &+ 1
            // Unsafe: skips the standard library's validation. Safe: every byte before `first` is below 0x80
            // (the scan stopped at the first that isn't), and such bytes are valid UTF-8 in any order.
            return unsafe UTF8Span(unchecked: Span(viewing: rest.extracting(unchecked: 0..<first)), isKnownASCII: true)
        }
        let text = try Self._utf8(in: rest, terminatedBy: terminator, from: first, ending: ending)
        _byteOffset = start &+ text.count &+ 1
        return text
    }

    /// The rest of ``read(utf8TerminatedBy:maxByteCount:)`` after a byte that isn't ASCII: the terminator found
    /// from `offset`, and the text validated in full. Out of line: it isn't generic.
    @export(implementation) @inline(never)
    @_lifetime(copy rest)
    internal static func _utf8(
        in rest: RawSpan, terminatedBy terminator: UInt8, from offset: Int, ending: BytesError
    ) throws(BytesError) -> UTF8Span {
        guard let end = rest.firstByteOffset(where: { $0.matching(terminator) }, from: offset) else { throw ending }
        guard let text = try? UTF8Span(validating: Span(viewing: rest.extracting(first: end))) else { throw .invalidValue }
        return text
    }

    /// Reads a field of exactly `width` bytes, returning the part before its first `padding` byte: a fixed-width
    /// name padded with NULs (tar's names, a PE section's name) or spaces. Consumes the whole field.
    ///
    /// ```swift
    /// let name = try reader.read(bytesPaddedTo: 100)   // tar: up to 100 bytes, NUL-padded
    /// ```
    ///
    /// - Parameters:
    ///   - width: The field's width in bytes.
    ///   - padding: The byte that fills the field after its value; NUL by default.
    /// - Returns: The bytes before the first `padding` byte: all `width` of them if there's none.
    /// - Throws: ``BytesError/insufficientData`` if fewer than `width` bytes remain; ``BytesError/invalidValue``
    ///   if `width` is negative. Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read(bytesPaddedTo width: Int, padding: UInt8 = 0) throws(BytesError) -> RawSpan {
        let field = try read(byteCount: width)
        guard let length = field.firstByteOffset(where: { $0.matching(padding) }) else { return field }
        // Unsafe: an unchecked sub-span. Safe: `length < field.byteCount`: it's the offset of a byte in `field`.
        return unsafe field.extracting(unchecked: 0..<length)
    }

    /// Reads a field of exactly `width` bytes as UTF-8, up to its first `padding` byte, as
    /// ``read(bytesPaddedTo:padding:)`` reads its bytes.
    ///
    /// ```swift
    /// let owner = try reader.read(utf8PaddedTo: 32)   // tar's user name
    /// ```
    ///
    /// - Parameters:
    ///   - width: The field's width in bytes.
    ///   - padding: The byte that fills the field after its value; NUL by default.
    /// - Returns: A UTF-8 view of the bytes before the first `padding` byte.
    /// - Throws: As ``read(bytesPaddedTo:padding:)``, and ``BytesError/invalidValue`` if those bytes aren't valid
    ///   UTF-8. Nothing is consumed either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func read(utf8PaddedTo width: Int, padding: UInt8 = 0) throws(BytesError) -> UTF8Span {
        let start = _byteOffset
        let bytes = try read(bytesPaddedTo: width, padding: padding)
        guard let text = UTF8Span(validating: bytes) else {
            _byteOffset = start
            throw .invalidValue
        }
        return text
    }

    /// Reads UTF-16 code units in `byteOrder` up to the next `terminator` unit, and consumes the terminator too:
    /// a NUL-terminated UTF-16 name, as 7z's file names and PE's resource strings are stored.
    ///
    /// ```swift
    /// let name = try reader.read(utf16TerminatedBy: 0, .littleEndian)
    /// ```
    ///
    /// The terminator is found at whole code units from the cursor, not at any byte. Text that's all ASCII is
    /// copied a unit at a time; anything else is transcoded with unpaired surrogates replaced by U+FFFD, as
    /// `String(decoding:as:)` does.
    ///
    /// - Parameters:
    ///   - terminator: The code unit that ends the text; usually 0.
    ///   - byteOrder: The code units' byte order.
    /// - Returns: The text, not including the terminator.
    /// - Throws: ``BytesError/insufficientData`` if no terminator follows, consuming nothing.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation)
    @_lifetime(self: copy self)
    mutating func read(utf16TerminatedBy terminator: UInt16, _ byteOrder: ByteOrder) throws(BytesError) -> String {
        precondition(_bitOffset == 0, "Reading text requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        let start = _byteOffset
        // Unsafe: an unchecked sub-span. Safe: `start <= span.byteCount` (the invariant).
        let rest = unsafe _bytes(from: start, byteCount: span.byteCount &- start)
        guard let (text, unitCount) = _UTF16Text.decode(rest, terminatedBy: terminator, bigEndian: byteOrder == .bigEndian) else {
            throw .insufficientData
        }
        _byteOffset = start &+ (unitCount &+ 1) &* 2
        return text
    }
}

/// The non-generic body of ``GenericBytesReader/read(utf16TerminatedBy:_:)``.
@usableFromInline
enum _UTF16Text {
    /// The text before the first `terminator` unit in `bytes`, and its count of units; `nil` if there's no
    /// terminator.
    @usableFromInline @inline(never)
    static func decode(_ bytes: RawSpan, terminatedBy terminator: UInt16, bigEndian: Bool) -> (String, Int)? {
        let unitCount = bytes.byteCount &>> 1
        var count = 0
        var isASCII = true
        while true {
            guard count < unitCount else { return nil }
            let unit = unit(bytes, at: count, bigEndian: bigEndian)
            if unit == terminator { break }
            isASCII = isASCII && unit < 0x80
            count &+= 1
        }
        if isASCII {
            let text = String(unsafeUninitializedCapacity: count) { buffer in
                for index in 0..<count {
                    // Unsafe: writes the string's uninitialized storage. Safe: `index < count`, the capacity;
                    // each byte is below 0x80, so valid UTF-8, and the count returned is the count written.
                    unsafe buffer[index] = UInt8(truncatingIfNeeded: unit(bytes, at: index, bigEndian: bigEndian))
                }
                return count
            }
            return (text, count)
        }
        var units: [UInt16] = []
        units.reserveCapacity(count)
        for index in 0..<count {
            units.append(unit(bytes, at: index, bigEndian: bigEndian))
        }
        return (String(decoding: units, as: UTF16.self), count)
    }

    /// The code unit at `index`, in its byte order.
    @inline(__always)
    static func unit(_ bytes: RawSpan, at index: Int, bigEndian: Bool) -> UInt16 {
        let raw = bytes.load(fromByteOffset: index &* 2, as: UInt16.self)
        return bigEndian ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)
    }
}

// MARK: - Writing sections

public extension GenericBytesWriter {
    /// Writes `bytes` preceded by their byte count as a `L` in `byteOrder`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to write.
    ///   - lengthType: The byte group to store the count as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the count.
    /// - Throws: ``BytesError/invalidValue`` if the count doesn't fit in `L`;
    ///   ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<L: ByteGroup>(_ bytes: RawSpan, prefixedBy lengthType: L.Type, _ byteOrder: ByteOrder) throws(BytesError) {
        precondition(_bitOffset == 0, "Writing a span requires byte alignment: call alignToByte() first")
        guard let length = L.Integer(exactly: bytes.byteCount), length <= L._mask else { throw .invalidValue }
        guard likely(remainingByteCount &- L.byteCount >= bytes.byteCount) else { throw .insufficientCapacity }
        try write(length, as: L.self, byteOrder)
        try write(bytes)
    }

    /// Writes `text`'s UTF-8 preceded by its byte count as a `L` in `byteOrder`.
    ///
    /// ```swift
    /// try writer.write(topic.utf8Span, prefixedBy: Byte2.self, .bigEndian) // an MQTT string
    /// ```
    ///
    /// - Parameters:
    ///   - text: The text to write.
    ///   - lengthType: The byte group to store the count as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the count.
    /// - Throws: ``BytesError/invalidValue`` if the count doesn't fit in `L`;
    ///   ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<L: ByteGroup>(_ text: UTF8Span, prefixedBy lengthType: L.Type, _ byteOrder: ByteOrder) throws(BytesError) {
        try write(text.span.bytes, prefixedBy: L.self, byteOrder)
    }

    /// Writes `bytes` followed by `terminator`: a C string's bytes (`terminatedBy: 0`).
    ///
    /// - Parameters:
    ///   - bytes: The bytes to write.
    ///   - terminator: The byte to end them with.
    /// - Throws: ``BytesError/invalidValue`` if `bytes` contains `terminator` (a reader would stop there);
    ///   ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write(_ bytes: RawSpan, terminatedBy terminator: UInt8) throws(BytesError) {
        precondition(_bitOffset == 0, "Writing a span requires byte alignment: call alignToByte() first")
        guard !bytes.containsByte(where: { $0.matching(terminator) }) else { throw .invalidValue }
        guard likely(remainingByteCount > bytes.byteCount) else { throw .insufficientCapacity }
        try write(bytes)
        try write(terminator)
    }

    /// Writes `text`'s UTF-8 followed by `terminator`: a C string (`terminatedBy: 0`).
    ///
    /// ```swift
    /// try writer.write(name.utf8Span, terminatedBy: 0)
    /// ```
    ///
    /// - Parameters:
    ///   - text: The text to write.
    ///   - terminator: The byte to end it with.
    /// - Throws: ``BytesError/invalidValue`` if `text` contains `terminator`;
    ///   ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written either way.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write(_ text: UTF8Span, terminatedBy terminator: UInt8) throws(BytesError) {
        try write(text.span.bytes, terminatedBy: terminator)
    }

    /// Writes a section whose byte count comes first, as a `L` in `byteOrder`: `body` writes the section
    /// with a writer of its own, and its byte count is filled in afterwards, with nothing moved or copied.
    ///
    /// ```swift
    /// try writer.write(sectionPrefixedBy: Byte2.self, .bigEndian) { (section) throws(BytesError) in
    ///     try section.write(id, as: Byte4.self, .bigEndian)
    ///     try section.write(name.utf8Span, prefixedBy: Byte2.self, .bigEndian)
    /// }
    /// ```
    ///
    /// If this throws, the cursor doesn't move, though bytes after it may have been overwritten.
    ///
    /// - Parameters:
    ///   - lengthType: The byte group to store the count as, such as `Byte2.self`.
    ///   - byteOrder: The byte order of the count.
    ///   - body: Writes the section with a writer over the free bytes after the count.
    /// - Returns: What `body` returns.
    /// - Throws: ``BytesError/insufficientCapacity`` if there isn't room for the count; ``BytesError/invalidValue``
    ///   if the section is too long for `L`; or whatever `body` throws.
    /// - Precondition: The cursor is byte-aligned.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<L: ByteGroup, R: ~Copyable>(
        sectionPrefixedBy lengthType: L.Type, _ byteOrder: ByteOrder, _ body: (inout Self) throws(BytesError) -> R
    ) throws(BytesError) -> R {
        precondition(_bitOffset == 0, "Writing a section requires byte alignment: call alignToByte() first")
        _assumeInvariant()
        guard likely(_bytes.byteCount &- _byteOffset >= L.byteCount) else { throw .insufficientCapacity }
        let prefixOffset = _byteOffset
        let sectionStart = prefixOffset &+ L.byteCount
        var written = 0
        let result = try _writeSection(from: sectionStart, written: &written, body)
        guard let length = L.Integer(exactly: written), length <= L._mask else { throw .invalidValue }
        // Unsafe: an unchecked store. Safe: the prefix's `L.byteCount` bytes were free at `prefixOffset` (checked
        // above), and the body wrote only after them.
        unsafe Store.group(L(length, byteOrder), to: &_bytes, at: prefixOffset)
        _byteOffset = sectionStart &+ written
        return result
    }

    /// Runs `body` with a writer over the free bytes from `start`, sets `written` to how many bytes it wrote,
    /// and returns its result. Capacity for `start` already checked.
    ///
    /// - Parameters:
    ///   - start: The byte offset where the section starts.
    ///   - written: Set to the number of bytes `body` wrote.
    ///   - body: Writes the section.
    /// - Returns: What `body` returns.
    /// - Throws: Whatever `body` throws.
    @export(implementation) @inline(__always)
    internal mutating func _writeSection<R: ~Copyable>(
        from start: Int, written: inout Int, _ body: (inout Self) throws(BytesError) -> R
    ) throws(BytesError) -> R {
        var section = Self(_writing: _bytes._mutatingExtracting(start...), bitOrder: bitOrder)
        let result = try body(&section)
        written = section.byteCount
        return result
    }
}
