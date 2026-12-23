internal import Bytes

// Reduce (methods 2–5): LZ77 whose output, a stream of bytes, is coded by follower sets: for each byte, the up to 32 that came
// after it most.
//
// First the sets, byte 255's to byte 0's: a count (6 bits), then that many bytes. Then the bytes, each by the one before (0
// at the start): if that one has no followers, 8 bits; else a bit, then 8 bits after a 1, or after a 0 a place in its set,
// as wide as the set's last place needs, and at least 1 bit.
//
// Those bytes are literals, but for 144. After it, 0 is a literal 144; any other byte V starts a match. V's low bits (8 less
// the level) are its length less 3; all ones, and the next byte is added. V's high bits are the distance's high byte, and the
// byte after is its low, less 1. Matches may start before the stream, among zeros.

extension PKZIPDecoder {
    static var escape: Int { 144 }
    /// For each byte before, an entry for each value of the next 6 bits: a flag and a place.
    static var followerEntries: Int { 256 * 64 }

    /// How the next byte is read, in 32 bits: where it starts if it's written in full (bits 0–5), the byte itself if it's a
    /// follower (8–15), what it takes (16–20), and whether it's written in full (24). Bit 23 is a place past the set, whose byte is then
    /// an escape: only those are checked for it.
    static func followerEntry(_ follower: Int, bitCount: Int) -> UInt32 { UInt32(follower &<< 8 | bitCount &<< 16) }
    static func plainEntry(from start: Int) -> UInt32 { UInt32(start | (start &+ 8) &<< 16 | 1 &<< 24) }
    static var pastTheSet: UInt32 { 1 << 23 }

    /// Decodes from `start` until the cursor reaches `limit` or the input ends.
    @unsafe
    mutating func expand(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int
    ) throws(BytesError) -> Run {
        guard case let .reduce(level) = coding else { preconditionFailure("Reduce's coding") }
        // Unsafe: the input's and the window's memory, and the sets'. Safe: passed on with the bounds given; every set's entries
        // are written before any is used.
        var run = start
        guard try unsafe readFollowers(input, count, at: &run.position) else { return run }
        let followers = unsafe UnsafePointer(workspace.pointer(Layout.followers, as: UInt32.self))
        let previous = previousByte
        var symbols = unsafe Self.expandFast(input, count, from: run, window, limit: limit, followers, previous: previous, level: level)
        if symbols.isValid, symbols.run.cursor < limit {
            symbols = unsafe Self.expandCarefully(
                input, count, from: symbols.run, window, limit: limit, followers, previous: symbols.previous, level: level
            )
        }
        guard symbols.isValid else { throw .invalidValue }
        previousByte = symbols.previous
        return symbols.run
    }

    /// Reads the follower sets left and writes their entries.
    ///
    /// - Returns: `false` if the input ends in one, the position after those before it.
    @unsafe
    private mutating func readFollowers(_ input: UnsafeRawPointer, _ count: Int, at position: inout Int) throws(BytesError) -> Bool {
        // Unsafe: bounded loads of the input, stores of entries. Safe: 64 entries for each of 256 bytes, which the region holds.
        guard headerLeft > 0 else { return true }
        let entries = unsafe workspace.pointer(Layout.followers, as: UInt32.self)
        var bits = BitRegister<LeastSignificantFirst>(byteOffset: position &>> 3)
        unsafe bits.refill(from: input, byteCount: count)
        bits.consume(bitCount: position & 7)
        while headerLeft > 0 {
            unsafe bits.refill(from: input, byteCount: count)
            let used = Int(truncatingIfNeeded: bits.read(bitCount: 6))
            guard bits.bitPosition <= count &<< 3 else { return false }
            guard used <= 32 else { throw .invalidValue }
            let end = bits.bitPosition &+ used &<< 3
            guard end <= count &<< 3 else { return false }
            let set = unsafe entries + (headerLeft &- 1) &<< 6
            if used == 0 {
                unsafe set.update(repeating: Self.plainEntry(from: 0), count: 64)
            } else {
                // 1 bit for one or two followers, 5 for 17 or more.
                let placeBits = max(1, Int.bitWidth &- (used &- 1).leadingZeroBitCount)
                let span = 2 &<< placeBits
                for place in 0..<(span &>> 1) {
                    unsafe set[2 &* place &+ 1] = Self.plainEntry(from: 1)
                    unsafe set[2 &* place] = Self.followerEntry(Self.escape, bitCount: 1 &+ placeBits) | Self.pastTheSet
                }
                for place in 0..<used {
                    if bits.bitCount < 8 { unsafe bits.refill(from: input, byteCount: count) }
                    unsafe set[2 &* place] = Self.followerEntry(Int(truncatingIfNeeded: bits.read(bitCount: 8)), bitCount: 1 &+ placeBits)
                }
                // The same for every value of the bits past the place.
                var filled = span
                while filled < 64 {
                    unsafe (set + filled).update(from: set, count: filled)
                    filled &<<= 1
                }
            }
            headerLeft &-= 1
            position = end
        }
        return true
    }

    // MARK: Symbols

    struct Symbols {
        var run: Run
        /// The last byte read.
        var previous: Int
        var isValid = true
    }

    /// The symbol loop away from the ends: ``expand(_:_:from:_:limit:_:previous:level:isCareful:)``.
    @unsafe @inline(never)
    private static func expandFast(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int,
        _ followers: UnsafePointer<UInt32>, previous: Int, level: Int
    ) -> Symbols {
        unsafe expand(input, count, from: start, window, limit: limit, followers, previous: previous, level: level, isCareful: false)
    }

    /// The same up to the ends.
    @unsafe @inline(never)
    private static func expandCarefully(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int,
        _ followers: UnsafePointer<UInt32>, previous: Int, level: Int
    ) -> Symbols {
        unsafe expand(input, count, from: start, window, limit: limit, followers, previous: previous, level: level, isCareful: true)
    }

    /// The symbol loop. Careful, it goes on until the cursor reaches `limit` or a symbol runs past the input; else it stops
    /// where an iteration could do either. `isCareful` is a constant.
    ///
    /// The bits, for a refill's 56: a byte takes 9 at most, and an iteration reads six: two literals, then a match's four.
    @unsafe @inline(__always)
    private static func expand(
        _ input: UnsafeRawPointer, _ count: Int, from start: Run, _ window: UnsafeMutableRawPointer, limit: Int,
        _ followers: UnsafePointer<UInt32>, previous: Int, level: Int, isCareful: Bool
    ) -> Symbols {
        // Unsafe: loads of the input, entry lookups, window stores and copies. Safe: a fast iteration starts with `fastInput`
        // bytes after the next to load, and the careful loop's refills are bounded; an entry's place is a byte and 6 bits; the
        // cursor starts below `limit`, which leaves the longest symbol and a copy's overrun; a match reaches back no more than
        // the history the window keeps.
        let lastInput = count &- fastInput
        let last = isCareful ? limit : limit &- 2
        guard isCareful || start.position &>> 3 <= lastInput, start.cursor < last else { return Symbols(run: start, previous: previous) }
        let lengthBits = 8 &- level
        let longFirst = (1 &<< lengthBits) &- 1
        var bits = BitRegister<LeastSignificantFirst>(byteOffset: start.position &>> 3)
        if isCareful { unsafe bits.refill(from: input, byteCount: count) } else { unsafe bits.refill(from: input) }
        bits.consume(bitCount: start.position & 7)
        var cursor = start.cursor, previous = previous
        /// The next byte, and its entry.
        @inline(__always) func next(_ bits: inout BitRegister<LeastSignificantFirst>, after previous: Int) -> (byte: Int, entry: UInt32) {
            let entry = unsafe followers[previous &<< 6 | Int(truncatingIfNeeded: bits.bits & 63)]
            // A branch: a follower then waits only for its entry (15% fewer cycles on text than choosing without one).
            let window = bits.bits
            bits.consume(bitCount: Int(truncatingIfNeeded: entry &>> 16 & 31))
            if likely(entry &>> 24 == 0) { return (Int(truncatingIfNeeded: UInt8(truncatingIfNeeded: entry &>> 8)), entry) }
            return (Int(truncatingIfNeeded: UInt8(truncatingIfNeeded: window &>> UInt64(truncatingIfNeeded: entry))), entry)
        }
        while cursor < last, isCareful || bits.nextByte <= lastInput {
            let mark = bits
            if isCareful { unsafe bits.refill(from: input, byteCount: count) } else { unsafe bits.refill(from: input) }
            var (byte, entry) = next(&bits, after: previous)
            if byte != escape {
                if isCareful {
                    guard bits.bitPosition <= count &<< 3 else { return Symbols(run: Run(position: mark.bitPosition, cursor: cursor), previous: previous) }
                }
                unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: byte), toByteOffset: cursor, as: UInt8.self)
                cursor &+= 1
                previous = byte
                if isCareful { continue }
                (byte, entry) = next(&bits, after: previous)
                if byte != escape {
                    unsafe window.storeBytes(of: UInt8(truncatingIfNeeded: byte), toByteOffset: cursor, as: UInt8.self)
                    cursor &+= 1
                    previous = byte
                    continue
                }
            }
            // An escape: a match, or 144 itself.
            let (value, second) = next(&bits, after: escape)
            var length = value & longFirst, before = value, problems = entry | second
            if length == longFirst {
                (before, entry) = next(&bits, after: value)
                length &+= before
                problems |= entry
            }
            var low = 0
            if value != 0 {
                (low, entry) = next(&bits, after: before)
                problems |= entry
            }
            if isCareful {
                // What was read past the input's end isn't there to be wrong.
                guard bits.bitPosition <= count &<< 3 else { return Symbols(run: Run(position: mark.bitPosition, cursor: cursor), previous: previous) }
            }
            guard problems & pastTheSet == 0 else {
                return Symbols(run: Run(position: bits.bitPosition, cursor: cursor), previous: previous, isValid: false)
            }
            if value == 0 {
                unsafe window.storeBytes(of: UInt8(escape), toByteOffset: cursor, as: UInt8.self)
                cursor &+= 1
                previous = 0
            } else {
                unsafe LZCopy.match(window + cursor, offset: (value &>> lengthBits) &<< 8 &+ low &+ 1, count: length &+ 3)
                cursor &+= length &+ 3
                previous = low
            }
        }
        return Symbols(run: Run(position: bits.bitPosition, cursor: cursor), previous: previous)
    }
}
