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
/// Layout: the primary lookup (`1 << bits` entries), then Bytes' `HuffmanTable.CanonicalCode` with each symbol's entry
/// without its length, in code order (its limits and offsets for the codes longer than the lookup).
@safe
struct RARCodeTable {
    let base: UnsafeMutableRawPointer
    /// The primary lookup's width.
    let bits: Int
    /// The alphabet's size.
    let symbolCount: Int

    static func byteCount(bits: Int, symbolCount: Int) -> Int {
        let size = 4 &* (1 &<< bits) &+ HuffmanTable.CanonicalCode<UInt32>.byteCount(symbolCount: symbolCount)
        return (size &+ 63) & ~63
    }

    @unsafe
    init(_ base: UnsafeMutableRawPointer, bits: Int, symbolCount: Int) {
        unsafe self.base = base
        self.bits = bits
        self.symbolCount = symbolCount
    }

    // Unsafe: typed views of the layout's regions. Safe: the owner's workspace holds `byteCount(bits:symbolCount:)`
    // bytes at `base`, 64-byte aligned, and the canonical code's region starts 64-byte aligned (the lookup's 4-byte
    // entries are at least 2^7).
    @inline(__always) var primary: UnsafeMutablePointer<UInt32> { unsafe base.assumingMemoryBound(to: UInt32.self) }
    @inline(__always) var canonical: HuffmanTable.CanonicalCode<UInt32> {
        unsafe HuffmanTable.CanonicalCode(base + 4 &* (1 &<< bits), symbolCount: symbolCount, maximumLength: 15)
    }

    /// Builds the tables from `lengths` (one per symbol, 0–15), each symbol's entry given by `entry` (its length is
    /// filled in here). With `pairs`, two literals (entries of kind `.symbol` with payloads below 256) share an
    /// entry wherever both codes fit the lookup.
    ///
    /// Any lengths are accepted, as unrar accepts them, and decode exactly as unrar's `MakeDecodeTables` and
    /// `DecodeNumber` decode them: a code's length is the first whose left-aligned limit is above the next bits (15
    /// if none below 15 is), a place past the used symbols gives symbol 0, and one past the alphabet the first place.
    /// (Archives exist whose content depends on it: libarchive's `test_read_format_rar5_bad_tables.rar` decodes to its
    /// CRC through an over-subscribed table.) The result depends only on the code's own bits, so lookups of any width
    /// give it.
    @inline(__always)
    func build(lengths: UnsafePointer<UInt8>, pairs: Bool = false, entry: (Int) -> RAREntry) {
        // Unsafe: the canonical code's build. Safe: `lengths` holds `symbolCount` lengths of 0–15 (the decoder's
        // table reader makes no others), and the lookup has `1 << bits` entries.
        unsafe canonical.build(
            lengths: lengths, primary: primary, primaryBits: bits, long: RAREntry(kind: .long, length: 0, payload: 0).raw,
            entry: { entry($0).raw }, withLength: { $0 | UInt32(truncatingIfNeeded: $1) }
        )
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

    /// The entry of a code longer than the lookup, from the next bits (`window`, the first at bit 63, at least 15
    /// valid): unrar's `DecodeNumber`, whose codes past every limit are 15 bits, and whose places past the symbols give
    /// symbol 0 within the alphabet and the first place past it (its zero-filled `DecodeNum`).
    @inline(__always)
    func decodeLong(_ window: UInt64) -> RAREntry {
        let (entry, length, _) = canonical.decode(window, from: bits &+ 1, outOfRange: .firstPlace)
        return RAREntry(raw: entry | UInt32(truncatingIfNeeded: length))
    }
}
