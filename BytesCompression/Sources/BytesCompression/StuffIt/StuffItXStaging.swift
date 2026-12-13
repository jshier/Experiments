internal import Bytes

// The input side of StuffIt X's block sorters (Cyanide, Iron): their streams mix bit fields (least significant bit
// first), whole bytes, and carry-less range coders reading a byte at a time, so the decoders stage their input and
// decode a step at a time (a header, or one symbol's or run's codes), each step only once enough is staged that it
// can't run out: ``StuffItXStaging/lookahead`` bytes past the position, or all the input. A step that reads past the
// input's end (into the zeros after it) means the stream was cut short.

/// Staged input for StuffIt X's Cyanide and Iron decoders: 64 KiB, zeros past what's staged, a byte position and the
/// bits left of the byte before it.
struct StuffItXStaging: ~Copyable {
    /// Bytes staged at once.
    static var capacity: Int { 1 << 16 }
    /// The most bytes one step reads (Iron's run: about 60 range-coder decodes, 3 bytes each at most; a header's P2
    /// integers, 16 bytes each at most).
    static var lookahead: Int { 512 }
    /// Zeros past the staged bytes: a step starting at or before the end reads at most ``lookahead`` past it.
    static var slack: Int { 1024 }

    let memory = CodecWorkspace(byteCount: capacity + slack, zeroed: true)
    /// Bytes staged, and the next byte to read.
    var count = 0
    var position = 0
    /// The bits not yet read of the byte before `position`, least significant first, and how many.
    var bits: UInt32 = 0
    var bitCount = 0
    /// All the input is staged: it ends at `count`.
    var ended = false

    /// The staged bytes.
    var base: UnsafeMutablePointer<UInt8> {
        unsafe memory.pointer(0, as: UInt8.self)
    }

    mutating func reset() {
        count = 0
        position = 0
        bits = 0
        bitCount = 0
        ended = false
        // Unsafe: zeroing the slack after no data. Safe: within the memory.
        unsafe base.initialize(repeating: 0, count: Self.slack)
    }

    /// Where reading is: a step that reads past what's staged goes back there.
    struct Mark {
        var position: Int
        var bits: UInt32
        var bitCount: Int
    }

    var mark: Mark {
        Mark(position: position, bits: bits, bitCount: bitCount)
    }

    mutating func restore(_ mark: Mark) {
        position = mark.position
        bits = mark.bits
        bitCount = mark.bitCount
    }

    /// Whether a step read past what's staged (into the zeros after it).
    var overran: Bool {
        position > count
    }

    /// After a step's fields: reading past what's staged means the step must wait for more input (or, at the input's
    /// end, that the stream was cut short).
    ///
    /// - Throws: ``BytesError/insufficientData`` if the position is past the staged bytes.
    func checkEnd() throws(BytesError) {
        if position > count { throw .insufficientData }
    }

    /// Moves what's left to the start once half is read (or it's full), then stages as much of `input` as fits.
    ///
    /// - Returns: The bytes of `input` staged.
    mutating func stage(_ input: RawSpan) -> Int {
        let base = unsafe base
        if position >= Self.capacity / 2 || (input.byteCount > 0 && position > 0 && count == Self.capacity) {
            let kept = max(0, count &- position)
            // Unsafe: a move within the staging area. Safe: `position..<count` is staged (or nothing is kept).
            unsafe base.update(from: base + min(position, count), count: kept)
            position &-= count &- kept
            count = kept
            // Unsafe: zeroing the slack past the data. Safe: `count` is at most the capacity; the slack follows it.
            unsafe (base + count).initialize(repeating: 0, count: Self.slack)
        }
        let staged = min(input.byteCount, Self.capacity &- count)
        guard staged > 0 else { return 0 }
        input.extracting(first: staged).withUnsafeBytes { bytes in
            // Unsafe: copying into the staging area. Safe: `staged` bytes fit before its capacity.
            unsafe (base + count).initialize(from: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), count: staged)
        }
        count &+= staged
        // Unsafe: zeroing the slack past the data. Safe: within the slack.
        unsafe (base + count).initialize(repeating: 0, count: Self.slack)
        return staged
    }

    // MARK: Fields (in steps: at most ``lookahead`` bytes past a position at or before the end)

    /// The next bit, least significant first within its byte.
    mutating func bit() -> UInt32 {
        if bitCount == 0 {
            // Unsafe: a staged byte or the zeros after. Safe: a step reads within the slack.
            bits = UInt32(unsafe base[position])
            position &+= 1
            bitCount = 8
        }
        let bit = bits & 1
        bits &>>= 1
        bitCount &-= 1
        return bit
    }

    /// Drops the rest of the current byte's bits.
    mutating func alignToByte() {
        bitCount = 0
    }

    /// The next whole byte (any bits left of the one before dropped).
    mutating func byte() -> UInt8 {
        bitCount = 0
        // Unsafe: a staged byte or the zeros after. Safe: a step reads within the slack.
        let byte = unsafe base[position]
        position &+= 1
        return byte
    }

    /// The next 4 bytes, big-endian.
    mutating func bigEndian32() -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            value = value &<< 8 | UInt32(byte())
        }
        return value
    }

    /// StuffIt X's P2 integer: 1 bits counting `n` (one more than the 1s), then bits until `n` of them are 1, the
    /// value they make less 1. At most 128 bits.
    ///
    /// - Throws: ``BytesError/invalidValue`` for 64 or more 1s, or a value past 64 bits.
    mutating func p2() throws(BytesError) -> UInt64 {
        var ones = 1
        while bit() == 1 {
            ones &+= 1
            guard ones < 64 else { throw .invalidValue }
        }
        var value: UInt64 = 0
        var place: UInt64 = 0
        while ones > 0 {
            guard place < 64 else { throw .invalidValue }
            if bit() == 1 {
                ones &-= 1
                value |= 1 &<< place
            }
            place &+= 1
        }
        return value &- 1
    }
}
