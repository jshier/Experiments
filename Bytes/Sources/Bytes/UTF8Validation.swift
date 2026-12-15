// MARK: - Viewing bytes as UTF-8

public extension UTF8Span {
    /// Views `bytes` as UTF-8 in which no byte matches `excluded`, or returns `nil` if the bytes aren't
    /// valid UTF-8 or any matches `excluded`.
    ///
    /// Both are checked in one pass in the usual case, ASCII: bytes below 0x80 are each a whole, valid
    /// UTF-8 character, so text that's ASCII and has no `excluded` byte needs no other check. Anything
    /// else is scanned for `excluded` again, then validated as `UTF8Span(validating: RawSpan)` validates it.
    ///
    /// ```swift
    /// let name = UTF8Span(validating: bytes, excluding: { $0.matching(0) }) // no U+0000
    /// ```
    ///
    /// - Parameters:
    ///   - bytes: The bytes to view.
    ///   - excluded: Builds the matches for one block of 16 bytes, as for `RawSpan.containsByte(where:)`;
    ///     no byte may match.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    init?(validating bytes: RawSpan, excluding excluded: (ByteLanes) -> ByteMatches) {
        if !bytes.containsByte(where: { $0.nonASCII | excluded($0) }) {
            // Unsafe: skips the standard library's validation. Safe: every byte was just checked to be
            // below 0x80, and such bytes are valid UTF-8 in any order. No safe initializer skips the standard
            // library's validation, an out-of-line scan; this check is inline, 16 bytes at a time.
            self = unsafe UTF8Span(unchecked: Span(viewing: bytes), isKnownASCII: true)
            return
        }
        // `excluded` first: the cheaper scan, and the only failure for ASCII.
        guard !bytes.containsByte(where: excluded), bytes._isValidUTF8(afterASCII: 0) else { return nil }
        // Unsafe: skips the standard library's validation. Safe: `_isValidUTF8` just validated every byte. The
        // bytes aren't ASCII: the first scan found a byte that's not ASCII or that matches `excluded`, and none
        // matches `excluded`.
        self = unsafe UTF8Span(unchecked: Span(viewing: bytes), isKnownASCII: false)
    }

    /// Views `bytes` as UTF-8, or returns `nil` if they aren't valid UTF-8.
    ///
    /// ASCII is checked first, inline, at `RawSpan.isASCII`'s speed. The bytes from the first 128-byte stretch
    /// that isn't ASCII on are validated 16 at a time with Keiser and Lemire's lookup algorithm ("Validating UTF-8
    /// in less than one instruction per byte", 2021; simdjson's and simdutf's), skipping 64-byte stretches of
    /// ASCII. On an M3 Ultra: about 160 GB/s for ASCII in L1, 16–19 GB/s for text that isn't, against the standard
    /// library's 110 and 2–3, which validates any input with a byte that isn't ASCII a byte at a time. Where lookups
    /// aren't single instructions (`ByteLanes.isLookupVectorized`), the standard library validates, from that stretch.
    ///
    /// - Parameter bytes: The bytes to view.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    init?(validating bytes: RawSpan) {
        let ascii = bytes._asciiPrefixBound
        if ascii == bytes.byteCount {
            // Unsafe: skips the standard library's validation. Safe: every byte was just checked to be below 0x80,
            // and such bytes are valid UTF-8 in any order.
            self = unsafe UTF8Span(unchecked: Span(viewing: bytes), isKnownASCII: true)
            return
        }
        guard bytes._isValidUTF8(afterASCII: ascii) else { return nil }
        // Unsafe: skips the standard library's validation. Safe: `_isValidUTF8` just validated the bytes from
        // `ascii` on, and those before it are ASCII. They aren't all ASCII: `_asciiPrefixBound` found a byte that
        // isn't.
        self = unsafe UTF8Span(unchecked: Span(viewing: bytes), isKnownASCII: false)
    }
}

public extension RawSpan {
    /// How many leading bytes are whole, valid UTF-8 characters: `byteCount` when all of them are. A name read from
    /// an archive, kept as far as it's valid (as RAR's tools keep one).
    ///
    /// ```swift
    /// let valid = name.utf8ValidPrefixByteCount
    /// guard valid == name.byteCount else { … }
    /// ```
    ///
    /// For the prefix as a string, use `String(validUTF8PrefixOf:)`.
    ///
    /// What `UTF8Span(validating:)` accepts is valid: no overlong forms, surrogates, code points past U+10FFFF, or
    /// stray continuation bytes; a character the bytes end inside isn't counted. The bytes are validated at
    /// `UTF8Span(validating: RawSpan)`'s speed first; only invalid ones are scanned again, from the first stretch that
    /// isn't ASCII, to find where the error starts.
    @inlinable @inline(__always)
    var utf8ValidPrefixByteCount: Int {
        let ascii = _asciiPrefixBound
        if ascii == byteCount || _isValidUTF8(afterASCII: ascii) { return byteCount }
        return _utf8ErrorOffset(afterASCII: ascii)
    }
}

public extension String {
    /// `bytes` as far as they're valid UTF-8 (``Swift/RawSpan/utf8ValidPrefixByteCount``): a name, owner, or comment
    /// from an archive kept as its tool keeps it, up to the first invalid character.
    ///
    /// ```swift
    /// let owner = String(validUTF8PrefixOf: field)
    /// ```
    ///
    /// - Parameter bytes: The bytes, valid UTF-8 or not.
    @inlinable
    init(validUTF8PrefixOf bytes: RawSpan) {
        // Can't be nil: the prefix is valid.
        self.init(copying: UTF8Span(validating: bytes.extracting(0..<bytes.utf8ValidPrefixByteCount))!)
    }
}

// MARK: - The scans

extension RawSpan {
    /// How many bytes at the start are known to be ASCII: `byteCount` if all are, otherwise at most the offset of the
    /// first byte that isn't (the start of the 128-byte stretch holding it, or 0). `isASCII`'s scan, keeping where it
    /// stopped.
    @inlinable @inline(__always)
    var _asciiPrefixBound: Int {
        let count = byteCount
        // `unlikely`: as in `isASCII`, the short path falls through.
        guard unlikely(count >= 64) else { return containsByte(where: { $0.nonASCII }) ? 0 : count }
        var offset = 0
        while count &- offset > 128 {
            // Unsafe: unchecked loads. Safe: `0 <= offset` and `offset + 128 < count`.
            if unsafe (_matches(in64BytesAt: offset, where: { $0.nonASCII }) | _matches(in64BytesAt: offset &+ 64, where: { $0.nonASCII })).any {
                return offset
            }
            offset &+= 128
        }
        // Unsafe: unchecked loads. Safe: as in `isASCII`: `count >= 64`, and the stride at `offset` is read only when
        // `offset + 64 < count`. The bytes before `offset` are ASCII, so it's a bound whichever block matches.
        let end = unsafe _matches(in64BytesAt: count &- 64, where: { $0.nonASCII })
        guard count &- offset > 64 else { return end.any ? offset : count }
        return unsafe (_matches(in64BytesAt: offset, where: { $0.nonASCII }) | end).any ? offset : count
    }

    /// Where the first byte that isn't part of a whole, valid UTF-8 character is (`byteCount` if there's none), given
    /// that the first `ascii` bytes are ASCII: the slow path of `utf8ValidPrefixByteCount`, after `_isValidUTF8` failed.
    ///
    /// - Precondition: `0 <= ascii <= byteCount`, and the first `ascii` bytes are below 0x80; not checked.
    @usableFromInline @inline(never)
    func _utf8ErrorOffset(afterASCII ascii: Int) -> Int {
        // The standard library's error starts where the first invalid or unfinished character does: at its lead byte
        // (a truncated, overlong, surrogate, or too-large sequence) or at the stray byte itself. Its validation starts
        // at `ascii`, a character boundary: no sequence starts in the ASCII before it.
        do throws(UTF8.ValidationError) {
            _ = try UTF8Span(validating: Span<UInt8>(viewing: extracting(ascii..<byteCount)))
            return byteCount
        } catch {
            return ascii &+ error.byteOffsets.lowerBound
        }
    }

    /// Whether the bytes are valid UTF-8, given that the first `ascii` are ASCII: Keiser and Lemire's lookup
    /// algorithm.
    ///
    /// Each byte is checked against the three before it: three table lookups (the high and low nibbles of the byte
    /// before, the high nibble of this one) give the errors each allows, and a byte is wrong where all three allow
    /// the same error, or where a lead two or three bytes back calls for a continuation that isn't there (or the
    /// reverse). Bytes before the span count as zeros, ASCII. Checking a byte twice changes nothing, so the last
    /// block overlaps the one before it; a sequence the last bytes start but don't finish is checked on its own.
    ///
    /// - Precondition: `0 <= ascii <= byteCount`, and the first `ascii` bytes are below 0x80; not checked.
    @usableFromInline @inline(never)
    func _isValidUTF8(afterASCII ascii: Int) -> Bool {
        guard ByteLanes.isLookupVectorized else {
            // A lane at a time, the lookups cost about what the standard library's byte loop does (the `Portable`
            // build: 0.96–1.24× its time), so it validates instead, from `ascii`: no sequence starts in the ASCII
            // before it.
            return (try? UTF8Span(validating: Span(viewing: extracting(ascii..<byteCount)))) != nil
        }
        let count = byteCount
        guard count >= 32 else { return _isValidShortUTF8() }
        var errors0 = SIMD16<UInt8>.zero, errors1 = SIMD16<UInt8>.zero
        var errors2 = SIMD16<UInt8>.zero, errors3 = SIMD16<UInt8>.zero
        var offset = ascii
        if offset < 3 {
            // The first block has bytes before it only in this window, as zeros.
            let window = (SIMD16<UInt8>.zero, load(fromByteOffset: 0, as: SIMD16<UInt8>.self))
            // Unsafe: loads from the window's pointer. Safe: offsets 13 through 31 of its 32 bytes.
            errors0 = Swift.withUnsafeBytes(of: window) { unsafe Self._utf8Errors(at: $0.baseAddress! + 16) }
            offset = 16
        }
        // Whether a sequence before `offset` may be unfinished: a stretch of ASCII after one needs its first block
        // checked.
        var unfinishedBefore = true
        // Four accumulators: one would be a chain, an `orr` per block (`LESSONS.md`, 2026-12-07).
        while count &- offset >= 64 {
            // Unsafe: unchecked loads. Safe: `3 <= offset` and `offset + 64 <= count`.
            let block0 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
            let block1 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 16, as: SIMD16<UInt8>.self)
            let block2 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 32, as: SIMD16<UInt8>.self)
            let block3 = unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ 48, as: SIMD16<UInt8>.self)
            if ByteMatches(highBits: (block0 | block1) | (block2 | block3)).any {
                // Unsafe: unchecked loads of the three bytes before each block. Safe: `3 <= offset`.
                errors0 |= unsafe _utf8Errors(block0, at: offset)
                errors1 |= unsafe _utf8Errors(block1, at: offset &+ 16)
                errors2 |= unsafe _utf8Errors(block2, at: offset &+ 32)
                errors3 |= unsafe _utf8Errors(block3, at: offset &+ 48)
                unfinishedBefore = true
            } else {
                // Unsafe: as above.
                if unfinishedBefore { errors0 |= unsafe _utf8Errors(block0, at: offset) }
                unfinishedBefore = false
            }
            offset &+= 64
        }
        while count &- offset > 16 {
            // Unsafe: unchecked loads. Safe: `3 <= offset` and `offset + 16 < count`.
            errors1 |= unsafe _utf8Errors(unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self), at: offset)
            offset &+= 16
        }
        // Unsafe: unchecked loads. Safe: `count >= 32`, so `count - 19 >= 0`.
        errors2 |= unsafe _utf8Errors(unsafeLoadUnaligned(fromUncheckedByteOffset: count &- 16, as: SIMD16<UInt8>.self), at: count &- 16)
        // A lead in the last three bytes whose sequence would end past them.
        let unfinished = load(fromByteOffset: count &- 1, as: UInt8.self) >= 0xC0
            || load(fromByteOffset: count &- 2, as: UInt8.self) >= 0xE0
            || load(fromByteOffset: count &- 3, as: UInt8.self) >= 0xF0
        let words = bitCast((errors0 | errors1) | (errors2 | errors3), to: SIMD2<UInt64>.self)
        return words[0] | words[1] == 0 && !unfinished
    }

    /// `_isValidUTF8` for fewer than 32 bytes: copied into 64 zeros at offset 16, then two blocks checked. The zeros
    /// after the bytes end any sequence they leave unfinished as an error, inside the two blocks.
    @inline(__always)
    func _isValidShortUTF8() -> Bool {
        let count = byteCount
        var window = (SIMD16<UInt8>.zero, SIMD16<UInt8>.zero, SIMD16<UInt8>.zero, SIMD16<UInt8>.zero)
        // Unsafe: stores into the window. Safe: every store ends by offset `16 + count <= 47` of its 64 bytes; each
        // pair of overlapping loads covers the span's `count` bytes, and stores them at their own offsets plus 16.
        Swift.withUnsafeMutableBytes(of: &window) { window in
            switch count {
            case 16...:
                unsafe window.storeBytes(of: load(fromByteOffset: 0, as: SIMD16<UInt8>.self), toByteOffset: 16, as: SIMD16<UInt8>.self)
                unsafe window.storeBytes(of: load(fromByteOffset: count &- 16, as: SIMD16<UInt8>.self), toByteOffset: count, as: SIMD16<UInt8>.self)
            case 8...:
                unsafe window.storeBytes(of: load(fromByteOffset: 0, as: UInt64.self), toByteOffset: 16, as: UInt64.self)
                unsafe window.storeBytes(of: load(fromByteOffset: count &- 8, as: UInt64.self), toByteOffset: count &+ 8, as: UInt64.self)
            case 4...:
                unsafe window.storeBytes(of: load(fromByteOffset: 0, as: UInt32.self), toByteOffset: 16, as: UInt32.self)
                unsafe window.storeBytes(of: load(fromByteOffset: count &- 4, as: UInt32.self), toByteOffset: count &+ 12, as: UInt32.self)
            default:
                for offset in 0..<count {
                    unsafe window.storeBytes(of: load(fromByteOffset: offset, as: UInt8.self), toByteOffset: offset &+ 16, as: UInt8.self)
                }
            }
        }
        // Unsafe: loads from the window's pointer. Safe: offsets 13 through 47 of its 64 bytes.
        let errors = Swift.withUnsafeBytes(of: window) { window in
            unsafe Self._utf8Errors(at: window.baseAddress! + 16) | Self._utf8Errors(at: window.baseAddress! + 32)
        }
        let words = bitCast(errors, to: SIMD2<UInt64>.self)
        return words[0] | words[1] == 0
    }

    /// The errors in `block`, the 16 bytes at `offset`, with the three bytes before each.
    ///
    /// - Precondition: `3 <= offset <= byteCount - 16`, and `block` is the bytes at `offset`; not checked.
    @unsafe @inline(__always)
    func _utf8Errors(_ block: SIMD16<UInt8>, at offset: Int) -> SIMD16<UInt8> {
        // Unsafe: unchecked loads. Safe: the caller's precondition puts offsets `offset - 3` through `offset + 14`
        // inside the span.
        unsafe Self._utf8Errors(
            block,
            previous1: unsafeLoadUnaligned(fromUncheckedByteOffset: offset &- 1, as: SIMD16<UInt8>.self),
            previous2: unsafeLoadUnaligned(fromUncheckedByteOffset: offset &- 2, as: SIMD16<UInt8>.self),
            previous3: unsafeLoadUnaligned(fromUncheckedByteOffset: offset &- 3, as: SIMD16<UInt8>.self)
        )
    }

    /// The errors in the 16 bytes at `pointer`, with the three bytes before each.
    ///
    /// - Precondition: the 19 bytes from `pointer - 3` are readable; not checked.
    @unsafe @inline(__always)
    static func _utf8Errors(at pointer: UnsafeRawPointer) -> SIMD16<UInt8> {
        // Unsafe: unaligned loads. Safe: the caller's precondition.
        unsafe _utf8Errors(
            pointer.loadUnaligned(as: SIMD16<UInt8>.self),
            previous1: pointer.loadUnaligned(fromByteOffset: -1, as: SIMD16<UInt8>.self),
            previous2: pointer.loadUnaligned(fromByteOffset: -2, as: SIMD16<UInt8>.self),
            previous3: pointer.loadUnaligned(fromByteOffset: -3, as: SIMD16<UInt8>.self)
        )
    }

    /// Nonzero lanes where `block`'s bytes, given the bytes one, two, and three before each, aren't valid UTF-8.
    ///
    /// The tables' bits are errors, as Keiser and Lemire number them: 0x01 a lead not followed by a continuation,
    /// 0x02 a continuation after ASCII, 0x04 an overlong three-byte sequence (E0 then 80–9F), 0x08 a code point
    /// above U+10FFFF (F4 or above, then 90–BF), 0x10 a surrogate (ED then A0–BF), 0x20 an overlong two-byte
    /// sequence (C0 or C1), 0x40 an overlong four-byte sequence (F0 then 80–8F) or one above U+10FFFF (F5 and up
    /// then 80–8F), 0x80 two continuations in a row. A pair of bytes is wrong where all three lookups have a bit;
    /// two continuations are wrong unless a three- or four-byte lead calls for them.
    @inline(__always)
    static func _utf8Errors(
        _ block: SIMD16<UInt8>, previous1: SIMD16<UInt8>, previous2: SIMD16<UInt8>, previous3: SIMD16<UInt8>
    ) -> SIMD16<UInt8> {
        // `Byte16` literals, in memory order: integer constants always fold (`LESSONS.md`).
        let firstHigh: Byte16 = 0x02_02_02_02_02_02_02_02_80_80_80_80_21_01_15_49
        let firstLow: Byte16 = 0xE7_A3_83_83_8B_CB_CB_CB_CB_CB_CB_CB_CB_DB_CB_CB
        let secondHigh: Byte16 = 0x01_01_01_01_01_01_01_01_E6_AE_BA_BA_01_01_01_01
        let four = SIMD16<UInt8>(repeating: 4)
        let errors = ByteLanes(previous1 &>> four).lookup(in: firstHigh.vector)
            & ByteLanes(previous1 & SIMD16(repeating: 0x0F)).lookup(in: firstLow.vector)
            & ByteLanes(block &>> four).lookup(in: secondHigh.vector)
        // 0x80 where this byte is the third or fourth of a sequence: it must be a continuation after a continuation,
        // which is the error 0x80 marks everywhere else.
        let continuing = SIMD16<UInt8>.zero.replacing(
            with: SIMD16(repeating: 0x80),
            where: (previous2 .>= SIMD16(repeating: 0xE0)) .| (previous3 .>= SIMD16(repeating: 0xF0))
        )
        return continuing ^ errors
    }
}
