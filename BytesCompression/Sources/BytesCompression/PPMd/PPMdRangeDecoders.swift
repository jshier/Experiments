// PPMd's range decoders: 7z's (7-Zip's `Ppmd7Dec.c`) and Dmitry Subbotin's carry-less one (RAR 2.9's PPMd blocks,
// 7-Zip's `Ppmd7aDec.c` and unrar's `coder.cpp`, with a bottom of 2^15; StuffIt X's Brimstone, with 2^16). The PPMd
// variant H model (`PPMdH`) is generic over them and specialized for each; Brimstone's own model (variant G) holds a
// carry-less one directly.
//
// Both read their input from memory the owner stages (`base`, `count`): a read past `count` returns 0 and sets
// `overrun`, so a symbol never suspends; the owner decodes a symbol only while at least ``symbolInput(maxOrder:)``
// bytes are staged (or the input has ended).

/// What the PPMd variant H model needs of a range decoder. Every requirement is cheap and inlined at its use (the
/// model is specialized for each decoder), and none throws: a total the range can't divide is the model's error to
/// return (`isDivisible`), and the carry-less decoder's dead state (a range of 0) fails the next division's check.
package protocol PPMdRangeDecoder {
    /// The current range, and the code relative to the range's low end.
    var range: UInt32 { get }
    var code: UInt32 { get }

    /// The staged input, read from `position`.
    var position: Int { get set }
    /// A read went past the staged input.
    var overrun: Bool { get }

    /// How many bytes ``start()`` reads.
    static var startByteCount: Int { get }
    /// The most bytes one normalization reads.
    static var bytesPerNormalization: Int { get }
    /// Whether the model applies unrar 7.3.2's extra checks of its own state before each symbol (RAR's coder: its
    /// model carries across files, so a damaged stream can leave state a later file starts from).
    static var checksModel: Bool { get }

    init(input base: UnsafeRawPointer)

    /// Points the decoder at `count` staged bytes at `base`, read from the start.
    @unsafe
    mutating func setInput(_ base: UnsafeRawPointer, count: Int)

    /// Reads the decoder's first bytes; false when they can't start a stream.
    mutating func start() -> Bool

    /// Divides the range into `total` parts and returns the part the code is in. The caller checks
    /// ``isDivisible(_:)`` first.
    mutating func threshold(_ total: UInt32) -> UInt32
    /// Narrows the range to `size` parts from `start` (of the last ``threshold(_:)``'s), without normalizing.
    mutating func decode(_ start: UInt32, _ size: UInt32)
    /// Reads bytes until the range is wide enough again.
    mutating func normalize()
    /// A binary context's first outcome: the range becomes `size0`, normalized.
    mutating func decodeBit0(_ size0: UInt32)
    /// A binary context's second outcome (the escape), not normalized.
    mutating func decodeBit1(_ size0: UInt32)
}

package extension PPMdRangeDecoder {
    /// Whether `total` can divide the range: neither 0 nor above it (7-Zip's `summFreq > Range` check, which keeps a
    /// damaged stream's division from trapping).
    @inline(__always)
    func isDivisible(_ total: UInt32) -> Bool {
        total &- 1 < range
    }

    /// The most input one symbol of a model of `maxOrder` reads: a normalization per context it escapes through (at
    /// most `maxOrder + 1`) and one for the binary or first context, plus 4 bytes of slack.
    @inline(__always)
    static func symbolInput(maxOrder: Int) -> Int {
        bytesPerNormalization &* (maxOrder &+ 2) &+ 4
    }
}

/// The staged input both decoders read.
@safe
package struct PPMdInput {
    /// The staged bytes: `count` of them, read up to `position`.
    package var base: UnsafeRawPointer
    package var count = 0
    package var position = 0
    /// A read went past `count`.
    package var overrun = false

    @inline(__always)
    package mutating func readByte() -> UInt32 {
        guard position < count else {
            overrun = true
            return 0
        }
        // Unsafe: a load from the staged input. Safe: `position` is below the staged count (checked above), and the
        // owner keeps the memory staged while it decodes.
        let byte = unsafe base.load(fromByteOffset: position, as: UInt8.self)
        position &+= 1
        return UInt32(byte)
    }
}

/// 7z's range decoder (7-Zip's `Ppmd7z_RangeDec`): a zero byte, then four of code; normalized to 2^24, a byte at a
/// time, at most two per step.
@safe
package struct SevenZipPPMdRangeDecoder: PPMdRangeDecoder {
    package var range: UInt32 = 0
    package var code: UInt32 = 0
    package var input: PPMdInput

    package static var startByteCount: Int { 5 }
    package static var bytesPerNormalization: Int { 2 }
    package static var checksModel: Bool { false }

    package init(input base: UnsafeRawPointer) {
        unsafe input = PPMdInput(base: base)
    }

    package var position: Int {
        @inline(__always) get { input.position }
        @inline(__always) set { input.position = newValue }
    }

    package var overrun: Bool { input.overrun }

    @unsafe
    package mutating func setInput(_ base: UnsafeRawPointer, count: Int) {
        // Unsafe: keeps the caller's pointer. Safe by the caller's contract: the memory stays staged while it decodes.
        unsafe input.base = base
        input.count = count
        input.position = 0
        input.overrun = false
    }

    package mutating func start() -> Bool {
        input.overrun = false
        code = 0
        range = 0xFFFF_FFFF
        guard input.readByte() == 0 else { return false }
        for _ in 0..<4 {
            code = code << 8 | input.readByte()
        }
        return code < 0xFFFF_FFFF
    }

    @inline(__always)
    package mutating func threshold(_ total: UInt32) -> UInt32 {
        range /= total
        return code / range
    }

    @inline(__always)
    package mutating func decode(_ start: UInt32, _ size: UInt32) {
        code &-= start &* range
        range &*= size
    }

    @inline(__always)
    package mutating func normalize() {
        if range < 1 << 24 {
            code = code << 8 | input.readByte()
            range <<= 8
            if range < 1 << 24 {
                code = code << 8 | input.readByte()
                range <<= 8
            }
        }
    }

    @inline(__always)
    package mutating func decodeBit0(_ size0: UInt32) {
        range = size0
        if range < 1 << 24 {
            code = code << 8 | input.readByte()
            range <<= 8
        }
    }

    @inline(__always)
    package mutating func decodeBit1(_ size0: UInt32) {
        code &-= size0
        range &-= size0
    }
}

/// The bottom of a carry-less range decoder: the narrowest range it keeps.
package protocol CarrylessRangeBottom {
    static var bottom: UInt32 { get }
}

/// RAR 2.9's bottom (unrar's `BOT`, 7-Zip's `Ppmd7aDec.c`): 2^15.
package enum RARRangeBottom: CarrylessRangeBottom {
    package static var bottom: UInt32 { 1 << 15 }
}

/// StuffIt X Brimstone's bottom: 2^16.
package enum BrimstoneRangeBottom: CarrylessRangeBottom {
    package static var bottom: UInt32 { 1 << 16 }
}

/// Dmitry Subbotin's carry-less range decoder (1999), with the code kept relative to the range's low end (7-Zip's
/// form): four bytes of code; normalized while the range's top byte isn't settled, and to at least `Bottom`.
@safe
package struct CarrylessRangeDecoder<Bottom: CarrylessRangeBottom>: PPMdRangeDecoder {
    package var low: UInt32 = 0
    package var range: UInt32 = 0
    package var code: UInt32 = 0
    package var input: PPMdInput

    /// Four bytes a normalization at most (the range then can't be narrower than 2^8 from a bottom of 2^15 or more
    /// after the first, and never 0 unless the stream is dead).
    package static var bytesPerNormalization: Int { 4 }
    package static var checksModel: Bool { true }
    package static var startByteCount: Int { 4 }

    package init(input base: UnsafeRawPointer) {
        unsafe input = PPMdInput(base: base)
    }

    package var position: Int {
        @inline(__always) get { input.position }
        @inline(__always) set { input.position = newValue }
    }

    package var overrun: Bool { input.overrun }

    @unsafe
    package mutating func setInput(_ base: UnsafeRawPointer, count: Int) {
        // Unsafe: keeps the caller's pointer. Safe by the caller's contract: the memory stays staged while it decodes.
        unsafe input.base = base
        input.count = count
        input.position = 0
        input.overrun = false
    }

    /// Reads four bytes of code; false when they're all 0xFF (7-Zip's check; unrar and Brimstone don't make it).
    package mutating func start() -> Bool {
        input.overrun = false
        low = 0
        code = 0
        range = 0xFFFF_FFFF
        for _ in 0..<4 {
            code = code << 8 | input.readByte()
        }
        return code < 0xFFFF_FFFF
    }

    @inline(__always)
    package mutating func threshold(_ total: UInt32) -> UInt32 {
        range /= total
        return code / range
    }

    @inline(__always)
    package mutating func decode(_ start: UInt32, _ size: UInt32) {
        let offset = start &* range
        low &+= offset
        code &-= offset
        range &*= size
    }

    /// Subbotin's normalization. A range of 0 (a dead stream: the low end's bits below the bottom all 0) stops it;
    /// the next ``PPMdRangeDecoder/isDivisible(_:)`` then fails, so the stream ends in an error rather than a loop.
    @inline(__always)
    package mutating func normalize() {
        while true {
            if (low ^ (low &+ range)) >= 1 << 24 {
                if range >= Bottom.bottom { return }
                range = (0 &- low) & (Bottom.bottom &- 1)
            }
            if range == 0 { return }
            code = code << 8 | input.readByte()
            range <<= 8
            low <<= 8
        }
    }

    @inline(__always)
    package mutating func decodeBit0(_ size0: UInt32) {
        range = size0
        normalize()
    }

    /// The escape: the rest of the range divided in 2^14 parts (`range >> 14` each), `size0` of them taken by the
    /// first outcome.
    @inline(__always)
    package mutating func decodeBit1(_ size0: UInt32) {
        low &+= size0
        code &-= size0
        range = (range & ~((1 << 14) - 1)) &- size0
    }
}
