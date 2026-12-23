internal import Bytes

// Lookup tables for the Huffman codes of LZ formats that write literals and match lengths with one code, read most
// significant bit first (RAR 2.0–5.0, LZX, LHA): canonical codes built from code lengths in symbol order.
//
// Each table is a primary lookup of `bits` bits whose entries carry everything the decoder needs for the symbol: the
// bits to consume, a kind, extra bits, and a payload (a literal, a length's base, a slot). Main tables also hold two
// literals in one entry where both codes fit the lookup. Codes longer than the lookup are rare by construction (they're
// the least frequent symbols): their entries say so, and the decoder finds them from the canonical limits.

/// A decoded symbol's entry: what the primary lookup holds, and what the slow path for long codes produces.
///
/// Bits 0–4: the bits to consume. 5–7: the kind. 8–15: extra bits to read after the code (a length's), or a pair's
/// first code length. 16–31: the payload.
///
/// A base of more than 16 bits (a far distance's) is stored as its bits above the extra ones, which are the only ones
/// it has: ``scaled(_:)`` puts them back. LHA's slots are 1, LHARK's 2 or 3, LZX's 2 or 3 and, from slot 36, the slot
/// less 34.
struct CodeEntry: Equatable {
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
        /// No code: the lengths left this part of the code space unassigned (tables whose rules refuse it), or a symbol
        /// the format's builder refuses.
        case invalid = 7
    }

    @inline(__always) var bitCount: Int { Int(raw & 31) }
    @inline(__always) var kindBits: UInt32 { (raw &>> 5) & 7 }
    @inline(__always) var kind: Kind { Kind(rawValue: kindBits)! }
    @inline(__always) var extra: Int { Int((raw &>> 8) & 0xFF) }
    @inline(__always) var payload: Int { Int(raw &>> 16) }

    /// The value of an entry whose payload is its base's bits above the extra ones: those, then `bits`, the extra ones.
    @inline(__always) func scaled(_ bits: Int) -> Int { payload &<< extra | bits }
}

/// A format's rules for its codes: constants of the table's type, so they fold away in every function a table reaches,
/// inlined or not (a stored maximum length would travel with the table and be loaded).
protocol CodeRules {
    /// The longest code, at most 24 bits.
    static var maximumLength: Int { get }
    /// What bits that aren't a code read as: ``CodeEntry/Kind/invalid``, or a symbol, as the format's own reader has it.
    static var outOfRange: HuffmanTable.OutOfRangeCodes { get }
}

/// Codes of at most 16 bits whose unassigned bits are an error (LZX's and LHA's): ``PairedCodeTable/decodeLong(_:)``
/// gives them as ``CodeEntry/Kind/invalid``, with no bits to consume. Build them with
/// ``PairedCodeTable/buildChecked(lengths:pairs:entry:)``.
enum StrictCodeRules: CodeRules {
    @inline(__always) static var maximumLength: Int { 16 }
    @inline(__always) static var outOfRange: HuffmanTable.OutOfRangeCodes { .invalid }
}

/// Whether `count` code lengths make a prefix code, complete or not: none past `maximumLength`, and no more codes than there's
/// space for.
@unsafe @inline(__always)
func codeSpaceHolds(_ lengths: UnsafePointer<UInt8>, count: Int, maximumLength: Int) -> Bool {
    // Unsafe: the lengths. Safe: the caller has `count` of them.
    var space: UInt64 = 0
    var longest: UInt8 = 0
    for symbol in 0..<count {
        let length = unsafe lengths[symbol]
        longest = max(longest, length)
        // Kraft's sum, in units of 2^-32 (a length of 0 is no code). A length past 31 wraps, and is refused anyway.
        space &+= length == 0 ? 0 : 1 &<< UInt64(truncatingIfNeeded: 32 &- (length & 31))
    }
    return longest <= UInt8(truncatingIfNeeded: maximumLength) && space <= 1 &<< 32
}

/// One code's tables, at a fixed place in a decoder's workspace.
///
/// Layout: the primary lookup (`1 << bits` entries), then Bytes' `HuffmanTable.CanonicalCode` with each symbol's entry
/// without its length, in code order (its limits and offsets for the codes longer than the lookup).
@safe
struct PairedCodeTable<Rules: CodeRules> {
    let base: UnsafeMutableRawPointer
    /// The primary lookup's width, 4 through one less than ``CodeRules/maximumLength``.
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
    // entries are at least 2^4).
    @inline(__always) var primary: UnsafeMutablePointer<UInt32> { unsafe base.assumingMemoryBound(to: UInt32.self) }
    @inline(__always) var canonical: HuffmanTable.CanonicalCode<UInt32> {
        unsafe HuffmanTable.CanonicalCode(base + 4 &* (1 &<< bits), symbolCount: symbolCount, maximumLength: Rules.maximumLength)
    }

    /// Builds the tables from `lengths` (one per symbol, 0 through ``CodeRules/maximumLength``), each symbol's entry
    /// given by `entry` (its length is filled in here). With `pairs`, two literals (entries of kind `.symbol` with
    /// payloads below 256) share an entry wherever both codes fit the lookup.
    ///
    /// Any lengths up to the maximum are accepted: a code's length is the first whose left-aligned limit is above the
    /// next bits (the maximum if none below it is), so over-subscribed and incomplete codes read the same with lookups
    /// of any width.
    @inline(__always)
    func build(lengths: UnsafePointer<UInt8>, pairs: Bool = false, entry: (Int) -> CodeEntry) {
        // Unsafe: the canonical code's build. Safe: `lengths` holds `symbolCount` lengths up to the maximum (the
        // decoder's table reader makes no others, and the build checks them), and the lookup has `1 << bits` entries.
        unsafe canonical.build(
            lengths: lengths, primary: primary, primaryBits: bits, long: CodeEntry(kind: .long, length: 0, payload: 0).raw,
            entry: { entry($0).raw }, withLength: { $0 | UInt32(truncatingIfNeeded: $1) }
        )
        if pairs { addPairs() }
    }

    /// ``build(lengths:pairs:entry:)`` for lengths from a stream that may hold anything: `false`, with the tables
    /// unusable, for a length past ``CodeRules/maximumLength`` or lengths that claim more than the whole code space,
    /// which no encoder makes. Incomplete codes build: only reading an unassigned code is an error. No lengths at all
    /// (every one 0) build a table of ``CodeEntry/Kind/invalid`` codes, if the rules are strict.
    @inline(__always)
    func buildChecked(lengths: UnsafePointer<UInt8>, pairs: Bool = false, entry: (Int) -> CodeEntry) -> Bool {
        // Unsafe: the lengths. Safe: `symbolCount` of them (the caller's, as `build`'s).
        guard unsafe codeSpaceHolds(lengths, count: symbolCount, maximumLength: Rules.maximumLength) else { return false }
        unsafe build(lengths: lengths, pairs: pairs, entry: entry)
        return true
    }

    /// Builds the code of one symbol that takes no bits, which LHA and LZX streams write when a block uses only one:
    /// every lookup gives `entry` (twice with `pairs`, if it's a literal).
    func buildSingle(_ entry: CodeEntry, pairs: Bool = false) {
        // Unsafe: fills the lookup. Safe: `1 << bits` entries; none is `.long`, so the canonical code isn't read.
        let isLiteral = entry.kindBits == CodeEntry.Kind.symbol.rawValue && entry.payload < 256
        let filled = pairs && isLiteral
            ? CodeEntry(kind: .pair, length: 0, extra: 0, payload: entry.payload | entry.payload &<< 8) : entry
        unsafe primary.update(repeating: filled.raw, count: 1 &<< bits)
    }

    /// Joins each literal whose code leaves room in the lookup with the literal that follows it, where that one's code
    /// fits the rest.
    private func addPairs() {
        let size = 1 &<< bits, mask = size &- 1
        for index in 0..<size {
            let entry = CodeEntry(raw: unsafe primary[index])
            guard entry.kindBits == CodeEntry.Kind.symbol.rawValue, entry.payload < 256 else { continue }
            let firstLength = entry.bitCount
            guard firstLength < bits else { continue }
            // The second code's bits: the rest of the index, then bits the lookup doesn't see.
            var second = CodeEntry(raw: unsafe primary[(index &<< firstLength) & mask])
            if second.kindBits == CodeEntry.Kind.pair.rawValue {
                // Already a pair: its first symbol is the one that starts there.
                second = CodeEntry(kind: .symbol, length: second.extra, payload: second.payload & 0xFF)
            }
            guard second.kindBits == CodeEntry.Kind.symbol.rawValue, second.payload < 256,
                  second.bitCount <= bits &- firstLength else { continue }
            unsafe primary[index] = CodeEntry(
                kind: .pair, length: firstLength &+ second.bitCount, extra: firstLength,
                payload: entry.payload | second.payload &<< 8
            ).raw
        }
    }

    /// The entry of a code longer than the lookup, from the next bits (`window`, the first at bit 63, at least
    /// ``CodeRules/maximumLength`` valid). Bits that aren't a code give what the rules say.
    @inline(__always)
    func decodeLong(_ window: UInt64) -> CodeEntry {
        let (entry, length, valid) = canonical.decode(window, from: bits &+ 1, outOfRange: Rules.outOfRange)
        // Always valid where the rules read such bits as a symbol: the test folds away.
        guard valid else { return CodeEntry(kind: .invalid, length: 0, payload: 0) }
        return CodeEntry(raw: entry | UInt32(truncatingIfNeeded: length))
    }
}
