internal import Bytes

/// What a string's escapes stand for.
@usableFromInline enum JSONEscapes {
    /// The room that's needed beyond the string's own count: copies go 16 bytes at a time.
    @inlinable static var slack: Int { 16 }

    /// Calls `body` with the bytes of the string from `start` to `end`, its escapes replaced. The escapes have been checked.
    @inlinable @inline(__always)
    static func withUnescaped<Result>(_ text: RawSpan, from start: Int, to end: Int, _ body: (RawSpan) -> Result) -> Result {
        withUnsafeTemporaryAllocation(byteCount: end &- start &+ slack, alignment: 1) { room in
            // Unsafe: writes through the pointer, and a span over it. Safe: it has the room asked for, and `count` bytes of it are written.
            let place = unsafe room.baseAddress.unsafelyUnwrapped, count = unsafe unescape(text, from: start, to: end, into: place)
            return body(unsafe RawSpan(_unsafeStart: UnsafeRawPointer(place), byteCount: count))
        }
    }

    /// The string from `start` to `end`, its escapes replaced. The escapes have been checked.
    @inline(never)
    static func string(in text: RawSpan, from start: Int, to end: Int) -> String {
        let capacity = end &- start &+ slack
        // (Not `withUnescaped`, whose closure isn't specialized here: a quarter of the time of a text with many. And a temporary allocation of more than 1,024 bytes is the heap's,
        // so a long string is written in its own.)
        guard capacity <= 1024 else {
            // Unsafe: writes through a pointer. Safe: into the room that `unescape` asks for, and it says how much it wrote.
            return String(unsafeUninitializedCapacity: capacity) { room in
                unsafe unescape(text, from: start, to: end, into: UnsafeMutableRawPointer(room.baseAddress.unsafelyUnwrapped))
            }
        }
        return withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 16) { room in
            // Unsafe: as above, and a span over what was written. Safe: it has the room, and nothing keeps the span. (Whole characters of a valid text, and scalars' own.)
            let place = unsafe room.baseAddress.unsafelyUnwrapped, count = unsafe unescape(text, from: start, to: end, into: place)
            return unsafe RawSpan(_unsafeStart: UnsafeRawPointer(place), byteCount: count).string(isASCII: false)
        }
    }

    /// Writes the bytes from `start` to `end` with their escapes replaced; returns how many there are, never more than there were.
    ///
    /// - Precondition: Unsafe: `room` has the string's count and ``slack``. The escapes have been checked.
    @unsafe @usableFromInline
    static func unescape(_ text: RawSpan, from start: Int, to end: Int, into room: UnsafeMutableRawPointer) -> Int {
        precondition(start >= 0 && start <= end && end <= text.byteCount, "A string outside its text")
        var offset = start, written = 0
        // The backslashes of 64 bytes at a time, so that each escape's place is known while the one before is replaced. `offset` is what has been read: backslashes before it are
        // parts of escapes (`\\`).
        var block = start
        while block < end, block &+ 80 <= text.byteCount {
            var backslashes = text.byteBlock(at: block).mask { $0.matching(UInt8(ascii: "\\")) }
            // (`<<` by a negative count would be a shift to the right: nothing may have been read since a block or more.)
            backslashes &= ~0 << max(offset &- block, 0) & ~(~0 << (end &- block))
            while backslashes != 0 {
                let place = block &+ backslashes.trailingZeroBitCount
                // What's before it, 16 bytes at a time.
                var copied = 0
                repeat {
                    // Unsafe, here and below: loads that aren't checked and stores through the pointer. Safe: at most 15 bytes past a place in the block, which 16 more bytes follow;
                    // and fewer than the string's count have been written, so there's the slack.
                    let bytes = unsafe text.unsafeLoadUnaligned(fromUncheckedByteOffset: offset &+ copied, as: SIMD16<UInt8>.self)
                    unsafe room.storeBytes(of: bytes, toByteOffset: written &+ copied, as: SIMD16<UInt8>.self)
                    copied &+= 16
                } while offset &+ copied < place
                written &+= place &- offset
                offset = place
                unsafe replace(in: text, at: &offset, into: room, at: &written)
                backslashes &= ~0 << (offset &- block)
            }
            block &+= 64
        }
        // What's left: no backslash if all blocks have been looked at, so there's nothing to wait for before the next 16 bytes.
        if block >= end {
            while offset < end, offset &+ 16 <= text.byteCount {
                let bytes = unsafe text.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                unsafe room.storeBytes(of: bytes, toByteOffset: written, as: SIMD16<UInt8>.self)
                offset &+= 16
                written &+= 16
            }
        }
        // The text's end.
        while offset < end {
            if offset &+ 16 <= text.byteCount {
                let bytes = unsafe text.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
                unsafe room.storeBytes(of: bytes, toByteOffset: written, as: SIMD16<UInt8>.self)
                let run = ByteLanes(bytes).matching(UInt8(ascii: "\\")).firstIndex ?? 16
                offset &+= run
                written &+= run
                if run == 16 { continue }
                if offset >= end { break }
            } else if text.byte(at: offset) != UInt8(ascii: "\\") {
                unsafe room.storeBytes(of: text.byte(at: offset), toByteOffset: written, as: UInt8.self)
                offset &+= 1
                written &+= 1
                continue
            }
            unsafe replace(in: text, at: &offset, into: room, at: &written)
        }
        // (What was copied after the string's end doesn't count. Never negative for a string with escapes that are right, which another text's token may not say.)
        return max(0, written &- (offset &- end))
    }

    /// Replaces the escape at `offset`, and moves both places past it.
    @unsafe @inline(__always)
    private static func replace(in text: RawSpan, at offset: inout Int, into room: UnsafeMutableRawPointer, at written: inout Int) {
        let code = text.byte(at: offset &+ 1)
        offset &+= 2
        guard code == UInt8(ascii: "u") else {
            // Unsafe, here and below: stores through the pointer. Safe: an escape is no shorter than what it stands for, and there's the slack.
            unsafe room.storeBytes(of: character(code), toByteOffset: written, as: UInt8.self)
            written &+= 1
            return
        }
        var scalar = codeUnit(in: text, at: offset)
        offset &+= 4
        if scalar & 0xF800 == 0xD800 {
            scalar = 0x10000 &+ (scalar &- 0xD800) &<< 10 &+ (codeUnit(in: text, at: offset &+ 2) &- 0xDC00)
            offset &+= 6
        }
        // UTF-8, 1 to 4 bytes from 6 or 12.
        let bytes: UInt32, length: Int
        switch scalar {
        case ..<0x80: (bytes, length) = (scalar, 1)
        case ..<0x800: (bytes, length) = (0x80C0 | scalar &>> 6 | (scalar & 0x3F) &<< 8, 2)
        case ..<0x10000: (bytes, length) = (0x80_80E0 | scalar &>> 12 | (scalar &>> 6 & 0x3F) &<< 8 | (scalar & 0x3F) &<< 16, 3)
        default: (bytes, length) = (0x8080_80F0 | scalar &>> 18 | (scalar &>> 12 & 0x3F) &<< 8 | (scalar &>> 6 & 0x3F) &<< 16 | (scalar & 0x3F) &<< 24, 4)
        }
        unsafe room.storeBytes(of: bytes.littleEndian, toByteOffset: written, as: UInt32.self)
        written &+= length
    }

    @inline(__always)
    private static func character(_ code: UInt8) -> UInt8 {
        // `b` 0x62, `f` 0x66, `n` 0x6E, `r` 0x72, `t` 0x74, all even: four bits for each, by bits 1 to 4. The others (`"`, `/`, `\`) are themselves.
        let letters: UInt64 = 0x8 << 4 | 0xC << 12 | 0xA << 28 | 0xD << 36 | 0x9 << 40
        return code < 0x60 ? code : UInt8(truncatingIfNeeded: letters &>> UInt64((code & 0x1E) &* 2) & 0xF)
    }

    /// Four hexadecimal digits, which they have to be.
    @inline(__always)
    private static func codeUnit(in string: RawSpan, at offset: Int) -> UInt32 {
        precondition(offset &+ 4 <= string.byteCount, "An escape past its string's end")
        // Unsafe: an unchecked load. Safe: just checked.
        let digits = unsafe string.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt32.self).bigEndian
        // A digit's low half is its value, a letter's is 9 less; then each pair's halves together, and the two pairs.
        let values = (digits & 0x0F0F_0F0F) &+ (digits &>> 6 & 0x0101_0101) &* 9
        let pairs = values | values &>> 4
        return pairs & 0xFF | pairs &>> 8 & 0xFF00
    }
}
