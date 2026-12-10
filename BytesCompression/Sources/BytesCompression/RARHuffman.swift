internal import Bytes

// The Huffman codes of RAR's LZ formats (RAR 2.0, 2.9–4.x, 5.0+): canonical codes of at most 15 bits, read most
// significant bit first, built from code lengths in symbol order (unrar's `MakeDecodeTables`).
//
// Each table is a primary lookup of `bits` bits whose entries carry everything the decoder needs for the symbol: the
// bits to consume, a kind, extra bits, and a payload (a literal, a length's base, a slot). The main tables also hold two
// literals in one entry where both codes fit the lookup (unrar and 7-Zip decode one symbol a lookup). Codes longer than
// the lookup are rare by construction (they're the least frequent symbols): their entries say so, and the decoder finds
// them from the canonical limits, as unrar does for every code past its quick bits.
//
// unrar derived from: `unpack.cpp` (`MakeDecodeTables`), `unpackinline.cpp` (`DecodeNumber`). The unRAR licence: "UnRAR
// source code may be used in any software to handle RAR archives without limitations free of charge, but cannot be used
// to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary.
// Distribution of modified UnRAR source code in separate form or as a part of other software is permitted, provided
// that full text of this paragraph, starting from "UnRAR source code" words, is included in license, or in
// documentation if license is not available, and in source code comments of resulting package."

/// A decoded symbol's entry: what the primary lookup holds, and what the slow path for long codes produces.
///
/// Bits 0–4: the bits to consume. 5–7: the kind. 8–15: extra bits to read after the code (a length's), or a pair's
/// first code length. 16–31: the payload.
struct RAREntry: Equatable {
    var raw: UInt32

    @inline(__always) init(raw: UInt32) { self.raw = raw }

    @inline(__always)
    init(kind: Kind, length: Int, extra: Int = 0, payload: Int) {
        raw = UInt32(truncatingIfNeeded: length) | kind.rawValue << 5 | UInt32(truncatingIfNeeded: extra) << 8
            | UInt32(truncatingIfNeeded: payload) << 16
    }

    enum Kind: UInt32 {
        /// A plain symbol (the payload), or a literal byte in a main table.
        case symbol = 0
        /// Two literals: the first in the payload's low byte, the second in its high byte; `extra` is the first's
        /// code length.
        case pair = 1
        /// A match length: the payload is its base, `extra` its extra bits (RAR5's main table and length table).
        case length = 2
        /// RAR5's filter symbol, 256.
        case filter = 3
        /// RAR5's 257: repeat the last match.
        case repeatLast = 4
        /// RAR5's 258–261: a previous distance, the payload its index (0–3).
        case repeatDistance = 5
        /// A code longer than the lookup: found by the slow path.
        case long = 6
        /// No code: the lengths left this part of the code space unassigned.
        case invalid = 7
    }

    @inline(__always) var bitCount: Int { Int(raw & 31) }
    @inline(__always) var kindBits: UInt32 { (raw &>> 5) & 7 }
    @inline(__always) var kind: Kind { Kind(rawValue: kindBits)! }
    @inline(__always) var extra: Int { Int((raw &>> 8) & 0xFF) }
    @inline(__always) var payload: Int { Int(raw &>> 16) }
}

/// One code's tables, at a fixed place in a decoder's workspace.
///
/// Layout: the primary lookup (`1 << bits` entries), the canonical limits and positions (16 each), the symbols in code
/// order (`symbolCount` 16-bit values), and each symbol's entry without its length (`symbolCount` entries).
@safe
struct RARCodeTable {
    let base: UnsafeMutableRawPointer
    /// The primary lookup's width.
    let bits: Int
    /// The alphabet's size.
    let symbolCount: Int

    static func byteCount(bits: Int, symbolCount: Int) -> Int {
        let size = 4 &* (1 &<< bits) &+ 4 &* 16 &+ 4 &* 16 &+ 2 &* symbolCount &+ 4 &* symbolCount
        return (size &+ 63) & ~63
    }

    @unsafe
    init(_ base: UnsafeMutableRawPointer, bits: Int, symbolCount: Int) {
        unsafe self.base = base
        self.bits = bits
        self.symbolCount = symbolCount
    }

    // Unsafe: typed views of the layout's regions. Safe: the owner's workspace holds `byteCount(bits:symbolCount:)`
    // bytes at `base`, 64-byte aligned, and each region is aligned for its type.
    @inline(__always) private var primaryBytes: Int { 4 &* (1 &<< bits) }
    @inline(__always) var primary: UnsafeMutablePointer<UInt32> { unsafe base.assumingMemoryBound(to: UInt32.self) }
    /// `limits[l]`: the first left-aligned 16-bit code past every code of `l` bits or fewer.
    @inline(__always) var limits: UnsafeMutablePointer<UInt32> {
        unsafe base.advanced(by: primaryBytes).assumingMemoryBound(to: UInt32.self)
    }

    /// `positions[l]`: the index in `sorted` of the first code of `l` bits.
    @inline(__always) var positions: UnsafeMutablePointer<UInt32> {
        unsafe base.advanced(by: primaryBytes &+ 64).assumingMemoryBound(to: UInt32.self)
    }

    @inline(__always) var sorted: UnsafeMutablePointer<UInt16> {
        unsafe base.advanced(by: primaryBytes &+ 128).assumingMemoryBound(to: UInt16.self)
    }

    @inline(__always) var symbolEntries: UnsafeMutablePointer<UInt32> {
        unsafe base.advanced(by: (primaryBytes &+ 128 &+ 2 &* symbolCount &+ 3) & ~3).assumingMemoryBound(to: UInt32.self)
    }

    /// Builds the tables from `lengths` (one per symbol, 0–15), each symbol's entry given by `entry` (its length is
    /// filled in here). With `pairs`, two literals (entries of kind `.symbol` with payloads below 256) share an
    /// entry wherever both codes fit the lookup.
    ///
    /// Any lengths are accepted, as unrar accepts them, and decode exactly as unrar's `MakeDecodeTables` and
    /// `DecodeNumber` decode them: a code's length is the first whose left-aligned limit is above the next 16 bits (15
    /// if none below 15 is), and a position past the symbols gives symbol 0. (Archives exist whose content depends on
    /// it: libarchive's `test_read_format_rar5_bad_tables.rar` decodes to its CRC through an over-subscribed table.)
    /// The result depends only on the code's own bits, so lookups of any width give it.
    @inline(__always)
    func build(lengths: UnsafePointer<UInt8>, pairs: Bool = false, entry: (Int) -> RAREntry) {
        var counts = InlineArray<16, UInt32>(repeating: 0)
        for symbol in 0..<symbolCount {
            // Unsafe: reads within the caller's `symbolCount` lengths.
            counts[Int(unsafe lengths[symbol] & 15)] &+= 1
        }
        counts[0] = 0
        // unrar's `DecodeLen` (the limits, left-aligned to 16 bits, more when over-subscribed) and `DecodePos`. (At most
        // 306 symbols: the limits stay below 2^24, increasing.)
        var code: UInt32 = 0
        var position: UInt32 = 0
        unsafe limits[0] = 0
        unsafe positions[0] = 0
        for length in 1..<16 {
            unsafe positions[length] = position
            code &+= counts[length]
            unsafe limits[length] = code &<< UInt32(16 &- length)
            position &+= counts[length]
            code &<<= 1
        }
        // The symbols in code order (`DecodeNum`, zeros past them), and each one's entry.
        var next = InlineArray<16, UInt32>(repeating: 0)
        for length in 0..<16 {
            next[length] = unsafe positions[length]
        }
        for symbol in 0..<symbolCount {
            unsafe sorted[symbol] = 0
        }
        for symbol in 0..<symbolCount {
            unsafe symbolEntries[symbol] = entry(symbol).raw
            let length = Int(unsafe lengths[symbol] & 15)
            guard length > 0 else { continue }
            unsafe sorted[Int(next[length])] = UInt16(truncatingIfNeeded: symbol)
            next[length] &+= 1
        }
        // The primary lookup: each length's range of indices, the rest long codes.
        let size = 1 &<< bits
        let shift = UInt32(16 &- bits)
        var index = 0
        for length in 1...bits {
            let end = min(Int(unsafe limits[length] &>> shift), size)
            let step = bits &- length
            let base = index
            while index < end {
                let position = Int(unsafe positions[length]) &+ (index &- base) &>> step
                let symbol = position < symbolCount ? Int(unsafe sorted[position]) : 0
                unsafe primary[index] = unsafe symbolEntries[symbol] | UInt32(length)
                index &+= 1
            }
        }
        let long = RAREntry(kind: .long, length: 0, payload: 0).raw
        while index < size {
            unsafe primary[index] = long
            index &+= 1
        }
        if pairs { addPairs() }
    }

    /// Joins each literal whose code leaves room in the lookup with the literal that follows it, where that one's code
    /// fits the rest.
    private func addPairs() {
        let size = 1 &<< bits, mask = size &- 1
        for index in 0..<size {
            let entry = RAREntry(raw: unsafe primary[index])
            guard entry.kindBits == RAREntry.Kind.symbol.rawValue, entry.payload < 256 else { continue }
            let firstLength = entry.bitCount
            guard firstLength < bits else { continue }
            // The second code's bits: the rest of the index, then bits the lookup doesn't see.
            var second = RAREntry(raw: unsafe primary[(index &<< firstLength) & mask])
            if second.kindBits == RAREntry.Kind.pair.rawValue {
                // Already a pair: its first symbol is the one that starts there.
                second = RAREntry(kind: .symbol, length: second.extra, payload: second.payload & 0xFF)
            }
            guard second.kindBits == RAREntry.Kind.symbol.rawValue, second.payload < 256,
                  second.bitCount <= bits &- firstLength else { continue }
            unsafe primary[index] = RAREntry(
                kind: .pair, length: firstLength &+ second.bitCount, extra: firstLength,
                payload: entry.payload | second.payload &<< 8
            ).raw
        }
    }

    /// The entry of a code longer than the lookup, from the next 16 bits (left-aligned): unrar's `DecodeNumber`, whose
    /// codes past every limit are 15 bits, and whose positions past the symbols give the first sorted symbol
    /// (`DecodeNum[0]`: an incomplete code's unused codes).
    @inline(__always)
    func decodeLong(_ next16: UInt32) -> RAREntry {
        var length = bits &+ 1
        while length < 15, unsafe next16 >= limits[length] {
            length &+= 1
        }
        let offset = unsafe (next16 &- limits[length &- 1]) &>> UInt32(16 &- length)
        let position = Int(unsafe positions[length]) &+ Int(offset)
        let symbol = Int(unsafe sorted[position < symbolCount ? position : 0])
        return RAREntry(raw: unsafe symbolEntries[symbol] | UInt32(length))
    }
}

/// RAR's bits, most significant first, from a buffer with at least 16 readable bytes past its data (the decoders keep
/// that slack, zeros past the input's end).
struct RARBits {
    /// The next bit in bit 63; `count` of them valid (at least 56 after a refill).
    var bits: UInt64 = 0
    var count = 0
    /// The next byte to load, as an offset from the buffer's start.
    var next = 0

    /// Fills `bits` to at least 56 valid bits.
    ///
    /// - Precondition: 8 bytes are readable at `next` (the buffer's slack).
    @inline(__always)
    mutating func refill(_ buffer: UnsafeRawPointer) {
        // Unsafe: an 8-byte load. Safe: the caller keeps `next` within the data plus its slack.
        let word = UInt64(bigEndian: unsafe buffer.loadUnaligned(fromByteOffset: next, as: UInt64.self))
        bits |= word &>> UInt64(truncatingIfNeeded: count)
        next &+= (63 &- count) &>> 3
        count |= 56
    }

    /// The next `n` bits (1–32) without consuming them.
    @inline(__always)
    func peek(_ n: Int) -> UInt64 { bits &>> UInt64(truncatingIfNeeded: 64 &- n) }

    @inline(__always)
    mutating func consume(_ n: Int) {
        bits &<<= UInt64(truncatingIfNeeded: n)
        count &-= n
    }

    /// Reads `n` bits (0–32): 0 reads nothing.
    @inline(__always)
    mutating func read(_ n: Int) -> UInt64 {
        // A shift by 64 is 0 in Swift's `&>>` only for the masked count: guard the 0 case without a branch.
        let value = (bits &>> 1) &>> UInt64(truncatingIfNeeded: 63 &- n)
        consume(n)
        return value
    }

    /// The bit position: bits consumed from the buffer's start.
    @inline(__always) var position: Int { next &* 8 &- count }

    /// Moves to bit `position` and refills.
    ///
    /// - Precondition: 8 bytes are readable at `position / 8`.
    @inline(__always)
    mutating func seek(to position: Int, _ buffer: UnsafeRawPointer) {
        next = position &>> 3
        bits = 0
        count = 0
        unsafe refill(buffer)
        consume(position & 7)
    }

    /// Skips to the next byte boundary.
    @inline(__always)
    mutating func alignToByte() {
        consume(count & 7)
    }
}
