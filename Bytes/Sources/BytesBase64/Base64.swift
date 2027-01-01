public import Bytes

/// Base64 encoding and decoding (RFC 4648), from an `AlignedBytesReader` into an `AlignedBytesWriter`: no allocation, and
/// vectorized. Decoding is in `Decoding.swift`: ``decode(_:into:alphabet:padding:)-(AlignedBytesReader,_,_,_)``.
///
/// ```swift
/// var reader = AlignedBytesReader(bytes.span)
/// var output = [UInt8](repeating: 0, count: Base64.encodedByteCount(of: bytes.count))
/// var span = output.mutableSpan
/// var writer = AlignedBytesWriter(&span)
/// try Base64.encode(&reader, into: &writer)
/// ```
///
/// Two kernels:
/// - **ARM64** (`ByteLanes.isLookupVectorized`): 48-byte blocks, 33 instructions each, with Bytes' NEON
///   helpers, then 12 bytes at a time, the last 12 perhaps some that are encoded already. Lookups pair each
///   group's bytes as numbers of 16 bits, shifts and masks make the four 6-bit values of a group, one more
///   lookup maps them to the alphabet, and a last one puts them in order. About 23 GB/s on an M3 Ultra, a little
///   more than a C kernel that uses `ld3` and `st4`.
/// - **Elsewhere**: 3-byte groups to 4-character groups, mapped with arithmetic, which LLVM vectorizes
///   (on ARM64, to `ld3`, compares, and `st4`; 9 GB/s there). It's arithmetic, not a table: a table lookup
///   would be a gather, which stops the vectorizer.
public enum Base64 {
    /// The 64 characters: `A`–`Z`, `a`–`z`, `0`–`9`, then two that differ between alphabets.
    public struct Alphabet: Hashable, Sendable {
        /// The ASCII character for the value 62.
        public let character62: UInt8
        /// The ASCII character for the value 63.
        public let character63: UInt8

        /// `+` and `/` (RFC 4648 section 4).
        @inlinable public static var standard: Alphabet { Alphabet(character62: UInt8(ascii: "+"), character63: UInt8(ascii: "/")) }
        /// `-` and `_`, safe in URLs and file names (RFC 4648 section 5).
        @inlinable public static var urlSafe: Alphabet { Alphabet(character62: UInt8(ascii: "-"), character63: UInt8(ascii: "_")) }

        /// An alphabet of `A`–`Z`, `a`–`z`, `0`–`9`, and two more characters.
        ///
        /// Neither character is checked. Decoding uses the vectorized block kernel when both fit with the
        /// letters and digits in a window of 80 consecutive ASCII characters (as `+`/`/` and `-`/`_` do), and
        /// the portable kernel otherwise.
        ///
        /// - Parameters:
        ///   - character62: The character for the value 62.
        ///   - character63: The character for the value 63.
        @inlinable
        public init(character62: UInt8, character63: UInt8) {
            self.character62 = character62
            self.character63 = character63
        }

        /// The 64 characters as four vectors, for `ByteLanes.lookup(in:)`.
        @inlinable
        var table: (SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>) {
            // The last two characters come in one move to a vector register. (As `SIMD16(119, …, character62, character63)` this compiled to 16 lane inserts with Swift 6.4.2.)
            let last: Byte16 = 0x77_78_79_7A_30_31_32_33_34_35_36_37_38_39_00_00 // "w"–"z", "0"–"9"
            let lastLane: Byte16 = 0x00_00_00_00_00_00_00_00_00_00_00_00_00_00_FF_FF
            let pair = SIMD8<UInt16>(repeating: UInt16(character62) | UInt16(character63) &<< 8)
            return ([65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80], // "A"–"P"
                    [81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 97, 98, 99, 100, 101, 102], // "Q"–"Z", "a"–"f"
                    [103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118], // "g"–"v"
                    last.vector | bitCast(pair, to: SIMD16<UInt8>.self) & lastLane.vector)
        }

        /// What to add from 62 on top of the digits' offset to get `character62`, then from 63 on top of that to
        /// get `character63` (wrapping).
        @inlinable @inline(__always)
        var deltas: (UInt8, UInt8) {
            let from62 = character62 &- 62 &- 252
            return (from62, character63 &- 63 &- 252 &- from62)
        }
    }

    /// The length of `byteCount` bytes encoded: 4 characters per 3 bytes, with a last group of 1 or 2 bytes
    /// padded with `=` to 4 characters, or, without padding, 2 or 3.
    ///
    /// - Parameters:
    ///   - byteCount: The number of bytes to encode.
    ///   - padding: Whether the last group is padded with `=`.
    /// - Returns: The number of characters.
    /// - Precondition: `byteCount` is at least 0 and at most `Int.max / 4 * 3`.
    @inlinable
    public static func encodedByteCount(of byteCount: Int, padding: Bool = true) -> Int {
        precondition(byteCount >= 0 && byteCount <= Int.max / 4 * 3, "Byte count out of range")
        let (groups, remainder) = byteCount.quotientAndRemainder(dividingBy: 3)
        guard remainder > 0 else { return groups &* 4 }
        return groups &* 4 &+ (padding ? 4 : remainder &+ 1)
    }

    /// Encodes the rest of `reader` into `writer`.
    ///
    /// - Parameters:
    ///   - reader: The bytes to encode, from its position to the end of its span. Byte-aligned; left at the
    ///     end.
    ///   - writer: Where the characters go. Byte-aligned.
    ///   - alphabet: The characters for 62 and 63.
    ///   - padding: Whether to pad the last group with `=` to 4 characters.
    /// - Throws: `BytesError.insufficientCapacity` if `writer` doesn't have room for
    ///   ``encodedByteCount(of:padding:)`` bytes; nothing has been read or written then.
    @inlinable
    public static func encode(
        _ reader: inout AlignedBytesReader, into writer: inout AlignedBytesWriter, alphabet: Alphabet = .standard, padding: Bool = true
    ) throws(BytesError) {
        let byteCount = reader.remainingByteCount
        let total = encodedByteCount(of: byteCount, padding: padding)
        guard writer.remainingByteCount >= total else { throw .insufficientCapacity }
        // Where table lookups are single instructions (ARM64): 48-byte blocks, then 12 bytes at a time.
        if ByteLanes.isLookupVectorized {
            guard byteCount > 0 else { return }
            let bytes = reader.readRemainingBytes()
            try writer.write(UInt8.self, count: total, filling: { characters in
                if byteCount >= 16 {
                    encodeBlocks(bytes, into: &characters, alphabet: alphabet, padding: padding)
                } else {
                    encodeShort(bytes, into: &characters, alphabet: alphabet, padding: padding)
                }
            })
            return
        }
        // Elsewhere: 3-byte groups with arithmetic, then the last 1 or 2 bytes.
        let groups = try reader.read(viewing: InlineArray<3, UInt8>.self, count: byteCount / 3)
        try writer.write(InlineArray<4, UInt8>.self, count: groups.count, filling: { characters in
            encode(groups, into: &characters, alphabet: alphabet)
        })
        // The last 1 or 2 bytes: 2 or 3 characters, then padding.
        switch byteCount % 3 {
        case 1:
            let byte = try reader.read(UInt8.self)
            try writer.write(Byte(character(byte &>> 2, alphabet.deltas)))
            try writer.write(Byte(character((byte & 0b11) &<< 4, alphabet.deltas)))
            if padding { try writer.write("==") }
        case 2:
            let bytes = try reader.read(Byte2.self, .bigEndian)
            try writer.write(Byte(character(UInt8(truncatingIfNeeded: bytes &>> 10), alphabet.deltas)))
            try writer.write(Byte(character(UInt8(truncatingIfNeeded: bytes &>> 4) & 0b11_1111, alphabet.deltas)))
            try writer.write(Byte(character(UInt8(truncatingIfNeeded: bytes &<< 2) & 0b11_1100, alphabet.deltas)))
            if padding { try writer.write("=") }
        default:
            break
        }
    }

    /// Encodes `bytes` into `writer`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to encode.
    ///   - writer: Where the characters go. Byte-aligned.
    ///   - alphabet: The characters for 62 and 63.
    ///   - padding: Whether to pad the last group with `=` to 4 characters.
    /// - Throws: `BytesError.insufficientCapacity` if `writer` doesn't have room for
    ///   ``encodedByteCount(of:padding:)`` bytes; nothing has been written then.
    @inlinable
    public static func encode(
        _ bytes: RawSpan, into writer: inout AlignedBytesWriter, alphabet: Alphabet = .standard, padding: Bool = true
    ) throws(BytesError) {
        var reader = AlignedBytesReader(bytes)
        try encode(&reader, into: &writer, alphabet: alphabet, padding: padding)
    }

    /// `bytes` encoded as a `String`: one allocation, the string's (none for 15 characters or fewer).
    ///
    /// - Parameters:
    ///   - bytes: The bytes to encode.
    ///   - alphabet: The characters for 62 and 63.
    ///   - padding: Whether to pad the last group with `=` to 4 characters.
    /// - Returns: The encoded text.
    @inlinable
    public static func encodedString(_ bytes: RawSpan, alphabet: Alphabet = .standard, padding: Bool = true) -> String {
        String(utf8Capacity: encodedByteCount(of: bytes.byteCount, padding: padding)) { writer in
            // Can't throw: the writer has exactly the room the characters need.
            try! encode(bytes, into: &writer, alphabet: alphabet, padding: padding)
        }
    }

    // MARK: - The kernels

    /// Encodes 16 bytes or more with table lookups: blocks of 48 bytes, then the rest, 12 bytes at a time, of which the last may be some that are encoded already.
    /// Everything stays in registers, without copies of what doesn't fill a vector. Compiled once, here.
    ///
    /// Counted in a core's vector instructions, of which it starts four a cycle (a lookup in four registers is three of them, in three registers two, in two or
    /// one a single one), 48 bytes take 30: 4 lookups that pair each group's bytes, 10 shifts and masks, 12 for the alphabet, and 4 lookups for the order. `ld3` and
    /// `st4`, or the lookups and `zip`s that do the same, take 32 to 34.
    ///
    /// - Parameters:
    ///   - bytes: The input.
    ///   - characters: Receives the text, padding included: as many characters as it takes.
    ///   - alphabet: The characters for 62 and 63.
    ///   - padding: Whether the last group is padded with `=`.
    /// - Precondition: `bytes` has 16 bytes or more, and `characters` is as long as the text.
    @usableFromInline @inline(never)
    static func encodeBlocks(_ bytes: RawSpan, into characters: inout MutableSpan<UInt8>, alphabet: Alphabet, padding: Bool) {
        let count = bytes.byteCount, total = encodedByteCount(of: count, padding: padding)
        precondition(count >= 16 && characters.count == total)
        let table = alphabet.table
        var output = characters.mutableBytes
        // Unsafe, all of the loads and stores here: they aren't checked. Safe: every load is of 16 bytes that end at `count` at the latest and start at 0 at the earliest, and every
        // store of 16 (or 8) characters that end at `total` at the latest, as said at each.
        func load(_ offset: Int) -> SIMD16<UInt8> { unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self) }
        var offset = 0, place = 0
        while count &- offset >= 48 {
            // (48 bytes are left, and 64 characters at least.)
            let text = encodeBlock(load(offset), load(offset &+ 16), load(offset &+ 32), table: table)
            unsafe output.storeBytes(of: text.0, toUncheckedByteOffset: place, as: SIMD16<UInt8>.self)
            unsafe output.storeBytes(of: text.1, toUncheckedByteOffset: place &+ 16, as: SIMD16<UInt8>.self)
            unsafe output.storeBytes(of: text.2, toUncheckedByteOffset: place &+ 32, as: SIMD16<UInt8>.self)
            unsafe output.storeBytes(of: text.3, toUncheckedByteOffset: place &+ 48, as: SIMD16<UInt8>.self)
            offset &+= 48
            place &+= 64
        }
        guard offset < count else { return }
        // Each group's bytes in the order of `encodeGroups(_:table:)`, if they're the first 12 of 16.
        let pairs: Byte16 = 0x01_00_02_01_04_03_05_04_07_06_08_07_0A_09_0B_0A
        let order = pairs.vector, orderAfter4 = order &+ SIMD16(repeating: 4)
        if count &- offset > 12 {
            // The first 12: from a load that starts with them, or 4 bytes earlier where there are any. (More than 12 are left, which are more than 16 characters. At 0 there are 16 bytes.)
            let first = offset == 0 ? ByteLanes(order).lookup(in: load(0)) : ByteLanes(orderAfter4).lookup(in: load(offset &- 4))
            unsafe output.storeBytes(of: encodeGroups(first, table: table), toUncheckedByteOffset: place, as: SIMD16<UInt8>.self)
            offset &+= 12
            place &+= 16
            while count &- offset > 12 {
                // (The load ends after the 12 bytes.)
                let next = ByteLanes(orderAfter4).lookup(in: load(offset &- 4))
                unsafe output.storeBytes(of: encodeGroups(next, table: table), toUncheckedByteOffset: place, as: SIMD16<UInt8>.self)
                offset &+= 12
                place &+= 16
            }
        }
        // The last four groups, the last one with zeros for the bytes that it doesn't have: what's past the 16 bytes of a lookup is 0.
        let missing = (count &- offset) % 3 == 0 ? 0 : 3 &- (count &- offset) % 3
        let last = ByteLanes(orderAfter4 &+ SIMD16(repeating: UInt8(truncatingIfNeeded: missing))).lookup(in: load(count &- 16))
        var text = encodeGroups(last, table: table)
        if padding || missing == 0 {
            // (16 bytes are 24 characters, or 22 without padding.)
            let lanes: Byte16 = 0x00_01_02_03_04_05_06_07_08_09_0A_0B_0C_0D_0E_0F
            text.replace(with: SIMD16(repeating: UInt8(ascii: "=")), where: lanes.vector .>= SIMD16(repeating: UInt8(truncatingIfNeeded: 16 &- missing)))
            unsafe output.storeBytes(of: text, toUncheckedByteOffset: total &- 16, as: SIMD16<UInt8>.self)
        } else {
            // All but the last one or two characters, in two halves, of which the second takes some of the first's.
            let halves = bitCast(text, to: SIMD2<UInt64>.self), bits = UInt64(truncatingIfNeeded: missing &* 8)
            unsafe output.storeBytes(of: halves.x, toUncheckedByteOffset: total &+ missing &- 16, as: UInt64.self)
            unsafe output.storeBytes(of: halves.y &<< bits | halves.x &>> (64 &- bits), toUncheckedByteOffset: total &- 8, as: UInt64.self)
        }
    }

    /// Encodes 1 to 15 bytes with table lookups.
    ///
    /// - Parameters: As ``encodeBlocks(_:into:alphabet:padding:)``'s.
    @usableFromInline @inline(never)
    static func encodeShort(_ bytes: RawSpan, into characters: inout MutableSpan<UInt8>, alphabet: Alphabet, padding: Bool) {
        let count = bytes.byteCount, table = alphabet.table
        precondition(count > 0 && count < 16)
        let pairs: Byte16 = 0x01_00_02_01_04_03_05_04_07_06_08_07_0A_09_0B_0A
        // (Bytes past the last one are 0, as its group needs them.)
        let block = bytes.byteBlock(at: 0, padding: 0).lanes0.vector
        let first = encodeGroups(ByteLanes(pairs.vector).lookup(in: block), table: table)
        let second = encodeGroups(ByteLanes(pairs.vector &+ SIMD16(repeating: 12)).lookup(in: block), table: table)
        let text = bitCast([first, second] as InlineArray<2, SIMD16<UInt8>>, to: InlineArray<32, UInt8>.self)
        let dataCount = encodedByteCount(of: count, padding: false)
        for index in characters.indices { characters[index] = index < dataCount ? text[index] : UInt8(ascii: "=") }
    }

    /// The 64 characters of 48 bytes.
    ///
    /// A group's bytes `a`, `b`, `c` are taken as two numbers of 16 bits: in `ab` the first two values are the highest 12 bits, and in `bc` the others the lowest 12. A
    /// shift by 2 leaves one value of each pair in a byte of its own, done, and the other in the other byte, 2 bits too high.
    ///
    /// - Parameters:
    ///   - bytes0: Bytes 0 through 15, and the next ones.
    ///   - table: The alphabet's 64 characters (``Alphabet/table``).
    /// - Returns: The 64 characters, in order.
    @inline(__always)
    static func encodeBlock(
        _ bytes0: SIMD16<UInt8>, _ bytes1: SIMD16<UInt8>, _ bytes2: SIMD16<UInt8>, table: (SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>)
    ) -> (SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>) {
        // Groups 0 to 7 from the first 32 bytes, 8 to 15 from the last. (Memory order: the lower byte of each number first.)
        let order0: Byte16 = 0x01_00_04_03_07_06_0A_09_0D_0C_10_0F_13_12_16_15, order1: Byte16 = 0x09_08_0C_0B_0F_0E_12_11_15_14_18_17_1B_1A_1E_1D
        let one = SIMD16<UInt8>(repeating: 1), low = (bytes0, bytes1), high = (bytes1, bytes2)
        let first = firstTwo(ByteLanes(order0.vector).lookup(in: low)), second = lastTwo(ByteLanes(order0.vector &+ one).lookup(in: low))
        let third = firstTwo(ByteLanes(order1.vector).lookup(in: high)), fourth = lastTwo(ByteLanes(order1.vector &+ one).lookup(in: high))
        let lower = (ByteLanes(first).lookup(in: table), ByteLanes(second).lookup(in: table))
        let upper = (ByteLanes(third).lookup(in: table), ByteLanes(fourth).lookup(in: table))
        // The pairs in turn, each the other way round.
        let even: Byte16 = 0x01_00_11_10_03_02_13_12_05_04_15_14_07_06_17_16, odd: Byte16 = 0x09_08_19_18_0B_0A_1B_1A_0D_0C_1D_1C_0F_0E_1F_1E
        return (ByteLanes(even.vector).lookup(in: lower), ByteLanes(odd.vector).lookup(in: lower), ByteLanes(even.vector).lookup(in: upper), ByteLanes(odd.vector).lookup(in: upper))
    }

    /// What the lower byte of each 16 bits still has to be shifted by: 2 to the right.
    @inline(__always)
    private static var lowerBytesDown2: ByteLanes { ByteLanes((0xFE_00_FE_00_FE_00_FE_00_FE_00_FE_00_FE_00_FE_00 as Byte16).vector) }

    /// The values of each group's first 12 bits, the second one first, from its first two bytes as a number.
    @inline(__always)
    private static func firstTwo(_ numbers: SIMD16<UInt8>) -> SIMD16<UInt8> {
        let shifted = bitCast(numbers, to: SIMD8<UInt16>.self) &>> SIMD8(repeating: 2)
        return ByteLanes(bitCast(shifted, to: SIMD16<UInt8>.self)).shifted(by: lowerBytesDown2).vector
    }

    /// The values of each group's last 12 bits, the last one first, from its last two bytes as a number.
    @inline(__always)
    private static func lastTwo(_ numbers: SIMD16<UInt8>) -> SIMD16<UInt8> {
        let shifted = bitCast(numbers, to: SIMD8<UInt16>.self) &<< SIMD8(repeating: 2)
        return ByteLanes(bitCast(shifted, to: SIMD16<UInt8>.self)).shifted(by: lowerBytesDown2).vector & SIMD16(repeating: 0b11_1111)
    }

    /// The 16 characters of four groups, each as `ab` and `bc`, numbers of 16 bits as in ``encodeBlock(_:_:_:table:)``.
    @inline(__always)
    static func encodeGroups(_ pairs: SIMD16<UInt8>, table: (SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>, SIMD16<UInt8>)) -> SIMD16<UInt8> {
        // As there, with both shifts at once, and then each pair the other way round.
        let by2: Byte16 = 0xFE_FF_02_00_FE_FF_02_00_FE_FF_02_00_FE_FF_02_00, swapped: Byte16 = 0x01_00_03_02_05_04_07_06_09_08_0B_0A_0D_0C_0F_0E
        let values = ByteLanes(pairs).shiftedHalfWords(by: ByteLanes(by2.vector)).shifted(by: lowerBytesDown2).vector & SIMD16(repeating: 0b11_1111)
        return ByteLanes(swapped.vector).lookup(in: ByteLanes(values).lookup(in: table))
    }

    /// Encodes each 3-byte group into 4 characters. Compiled once, here, and checked to vectorize: a
    /// typed-span-to-typed-span loop with no table lookups (see the type's documentation). `package`, so
    /// the tests can call it on ARM64 (where `encode` doesn't) without `@testable`, which release builds
    /// don't support.
    ///
    /// - Parameters:
    ///   - groups: The input, 3 bytes per element.
    ///   - characters: Receives 4 characters per element.
    ///   - alphabet: The characters for 62 and 63.
    /// - Precondition: `characters` and `groups` have the same count.
    @usableFromInline @inline(never)
    package static func encode(
        _ groups: Span<InlineArray<3, UInt8>>, into characters: inout MutableSpan<InlineArray<4, UInt8>>,
        alphabet: Alphabet
    ) {
        precondition(characters.count == groups.count)
        let deltas = alphabet.deltas
        for index in groups.indices {
            let group = groups[index]
            characters[index] = [
                character(group[0] &>> 2, deltas),
                character((group[0] & 0b11) &<< 4 | group[1] &>> 4, deltas),
                character((group[1] & 0b1111) &<< 2 | group[2] &>> 6, deltas),
                character(group[2] & 0b11_1111, deltas),
            ]
        }
    }

    /// The character for a 6-bit value: `A`–`Z` from 0, `a`–`z` from 26, `0`–`9` from 52, then the
    /// alphabet's two. The value plus an offset per range: 65 (`A` − 0), then 6 more from 26 (`a` − 26),
    /// 181 more from 52 (`0` − 52, wrapping), then the alphabet's deltas from 62 and from 63.
    ///
    /// No compares: written with `if`s or ternaries, the range tests are correlated (a value of at least
    /// 62 is at least 52), and LLVM threads them into branches instead of selects, depending on the pass
    /// pipeline, and branches stop the loop from vectorizing. Arithmetic can't become a branch.
    ///
    /// - Parameters:
    ///   - value: A value from 0 through 63.
    ///   - deltas: The alphabet's ``Alphabet/deltas``.
    /// - Returns: The character.
    @inlinable @inline(__always)
    static func character(_ value: UInt8, _ deltas: (UInt8, UInt8)) -> UInt8 {
        let from26 = mask(value, atLeast: 26)
        let from52 = mask(value, atLeast: 52)
        let from62 = mask(value, atLeast: 62)
        let from63 = mask(value, atLeast: 63)
        return value &+ 65 &+ (from26 & 6) &+ (from52 & 181) &+ (from62 & deltas.0) &+ (from63 & deltas.1)
    }

    /// `0xFF` if `value` (below 64) is at least `bound` (1 through 64), otherwise 0: the high bit of
    /// `value + 128 - bound`, which doesn't wrap for these ranges, spread to the whole byte.
    ///
    /// - Parameters:
    ///   - value: A value below 64.
    ///   - bound: The threshold, 1 through 64.
    /// - Returns: `0xFF` or 0.
    @inlinable @inline(__always)
    static func mask(_ value: UInt8, atLeast bound: UInt8) -> UInt8 {
        0 &- ((value &+ (128 &- bound)) &>> 7)
    }
}
