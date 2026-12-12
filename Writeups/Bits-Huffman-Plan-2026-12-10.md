# A shared bit register, a lenient canonical Huffman builder, the ring window, and the test writer: plan (2026-12-10)

M3 Ultra, macOS 27.2.1, Swift 6.4.4, Xcode 27.3. Implemented on 2026-12-11 with the review's amendments: see "Outcome" at the end, which
overrides the sections above where they differ.

**Line numbers** are from the working tree at `26c0059`. `RAR5Decoder.swift`, `LZWDecoder.swift` and
`RAR5StreamBuilder.swift` have uncommitted changes, so their numbers are the working tree's. Find each site by its
symbol if they move.

**Markers.** **[V]** means the claim was checked against the source or by a probe. **[J]** means a judgment: a design
choice, a priority, or an estimate.

**Probes** are in `~/Scratch/bits-plan.noindex`, all mine; delete them when this plan is done:

- `tree/` is a COW clone of Bytes and BytesCompression at the working tree ("before"). `tree-b/` is the proposal
  applied to RAR5 and bzip2 ("after"). Each has a scratch-only `BitsDriver` executable target. `TestData` is a symlink
  to the repository's.
- `BitsDriver/main.swift` counts `proc_pid_rusage` `ri_instructions` around one whole decode and keeps the minimum of
  the rounds. It decodes the inputs RAR5Benchmarks uses (VTK, sg2's 7 volumes, Braid, zeros) and bzip2's Silesia
  files (`bzip2 -9`, the benchmarks' cache) plus the two JSON inputs. It prints a CRC of the output, so before and
  after can be compared.
- `staging/BitRegister.swift` and `staging/HuffmanCanonical.swift` hold the API as probed. `-v1`/`-v2`/`-v3` are the
  rejected or earlier versions.
- `equiv/` is a differential of the old RAR and bzip2 builders against the new one.
- `driver-*.log`, `tests-*.log` and `build-debug-b.log` are the runs quoted below.

**Access** follows AGENTS.md:

- Everything new is `public` in Bytes, because BytesCompression (another package) uses it.
- The struct and the build are generic, so they and their members are `@export(implementation)`. Per-symbol members
  are also `@inline(__always)`.
- The two order enums are non-generic, so they are `@inlinable @inline(__always)`.
- The internal types that adopt the new API (`RARCodeTable`, `BZip2Tables`, `BZip2Bits`) keep `@inlinable` and
  `@usableFromInline` where they have them (swiftlang/swift#90225).
- Every `unsafe` expression carries a comment saying why it's safe.

## Summary

| # | Item | Verdict | Goes to | Access |
|---|---|---|---|---|
| 1 | `BitRegister<Order>`, `StaticBitOrder`, `MostSignificantBitFirst`, `LeastSignificantBitFirst` | keep | Bytes | public |
| 1a | RAR5 adopts (`RARBits` becomes the register) | keep, first | BytesCompression | internal |
| 1b | bzip2 adopts (`BZip2Bits` wraps the register and keeps its input bounds) | keep, second | BytesCompression | internal |
| 1c | DEFLATE `FastBits`, HPACK `BitState`, LZW, `BitBuffer`, Zstd's backward bits | **don't adopt** [J] | — | — |
| 2 | `HuffmanTable.CanonicalCode<Entry>`, `HuffmanTable.OutOfRangeCodes`, `HuffmanTable.addPairs` | keep | Bytes | public |
| 2a | RAR5's `RARCodeTable` on it (RAR's pair rules kept in RAR's closures) | keep, first | BytesCompression | internal |
| 2b | bzip2's `BZip2Tables` on it | keep, second | BytesCompression | internal |
| 3 | `LZRingWindow` extracted from RAR5 | **no** [J] | — | — |
| 4a | `RAR5StreamBuilder` writes through a `BytesWriter` | **no**: keep its writer, made word-at-a-time [J] | tests | — |
| 4b | `HuffmanCodeBuilder.canonicalCodewords(_:_:reversed:)` | keep (2 test users) | BytesCompression | package |

What the probes found, in short:

- The register costs nothing [V]. RAR5 with the register and RAR's old tables matched RAR5 with `RARBits`.
- The shared Huffman build is faster than the per-codec builds, not just within ±0.5%: RAR5 VTK −2.10%, sg2 −2.93%,
  Braid −8.85%, and bzip2 −0.00% to −0.81% [V]. The gain is from filling the primary table by code runs. RAR could
  get the same gain without sharing anything.
- The build's shape matters a lot. A first, per-index version cost RAR5 +1.8% on sg2 and bzip2's small JSON +49%
  [V]. The plan specifies the shape that was measured.

## 1. `BitRegister` (Bytes, public)

### The duplication [V]

| Site | Order | Refill | Notes |
|---|---|---|---|
| `RARBits`, `BytesCompression/Sources/BytesCompression/RARHuffman.swift:217-275` | MSB | unchecked, `refill(_ buffer:)` :228 | `read` :248 uses `(bits >> 1) >> (63 - n)`; `seek(to:_:)` :262 |
| `BZip2Bits`, `BZip2Decoder.swift:1080-1173` | MSB | checked; `refillSlowly` :1130 `@inline(never)` | a word loaded ahead for `decodeSymbols` :350 |
| `FastBits`, `DeflateDecoder.swift:1080-1123` | LSB | unchecked | `left` holds garbage above 6 bits; consume subtracts a whole table entry |
| LZW inline refill, `LZWDecoder.swift:236-246` | LSB | a byte loop that stops at the input's end | streaming, no slack |
| `BitState`, `HTTPBytes/Sources/HTTPBytes/Huffman/HPACKHuffman.swift:145-189` | MSB | `(~count & 63) >> 3`; the end word padded with ones | the fast loop subtracts whole entries (:324) |
| `BitBuffer`, `Bytes/Sources/Bytes/BitBuffer.swift:27`, refill :157 | run-time | checked per refill against a span | ~Copyable, ~Escapable |

The refill is the same everywhere:

- MSB: `bits |= word >> count`. LSB: `bits |= word << count`.
- Then `next += (63 - count) >> 3` and `count |= 56`.

### API

This is `staging/BitRegister.swift` as probed. Documentation comments are shortened here.

```swift
/// A bit order known at compile time.
public protocol StaticBitOrder {
    static var bitOrder: BitOrder { get }
    static func streamWord(_ littleEndian: UInt64) -> UInt64              // 8 loaded bytes as the next 64 bits
    static func append(_ word: UInt64, to bits: UInt64, after count: Int) -> UInt64
    static func peek(_ bits: UInt64, _ n: Int) -> UInt64                   // 1...56
    static func first(_ bits: UInt64, _ n: Int) -> UInt64                  // 0...56, no branch for 0
    static func dropping(_ n: Int, from bits: UInt64) -> UInt64
    static func appendByte(_ byte: UInt64, to bits: UInt64, after count: Int) -> UInt64
}
public enum MostSignificantBitFirst: StaticBitOrder { /* @inlinable @inline(__always) statics */ }
public enum LeastSignificantBitFirst: StaticBitOrder { /* … */ }

@frozen
public struct BitRegister<Order: StaticBitOrder>: BitwiseCopyable, Sendable {
    public var bits: UInt64    // the next bit at bit 63 (MSB) or bit 0 (LSB)
    public var count: Int      // valid bits, 0...63; 56...63 after a refill
    public var next: Int       // the next byte to load, from the base refills are given

    @export(implementation) @inline(__always) public init(byteOffset: Int = 0)
    @export(implementation) @inline(__always) public var position: Int               // next * 8 - count
    @export(implementation) @inline(__always) public mutating func refill(with word: UInt64)
    @unsafe @export(implementation) @inline(__always) public func word(at base: UnsafeRawPointer) -> UInt64
    @unsafe @export(implementation) @inline(__always) public mutating func refill(from base: UnsafeRawPointer)
    @unsafe @export(implementation) @inline(__always)
    public mutating func refill(from base: UnsafeRawPointer, count byteCount: Int)   // checked; zeros past the end
    @unsafe @export(implementation) @inline(never)
    public static func refillSlowly(_ bits: UInt64, _ count: Int, _ next: Int, _ base: UnsafeRawPointer,
                                    _ byteCount: Int) -> (UInt64, Int, Int)          // values in and out
    @export(implementation) @inline(__always) public func peek(_ n: Int) -> UInt64      // 1...56
    @export(implementation) @inline(__always) public mutating func consume(_ n: Int)    // 0...count
    @export(implementation) @inline(__always) public mutating func read(_ n: Int) -> UInt64  // 0...56
    @export(implementation) @inline(__always) public mutating func alignToByte()
    @unsafe @export(implementation) @inline(__always)
    public mutating func seek(toBitPosition position: Int, from base: UnsafeRawPointer)
}
```

Design notes:

- **The memory isn't stored** [J]. Each refill is given the base pointer. A decoder keeps the register in three
  registers and passes it by value to static helpers. This follows LESSONS' "hot state in locals". RAR5 already does
  it: `readFilter` (:1082) takes and returns `RARBits` by value, and the stage moves `bits.next` (:483).
- **The slack precondition**, in the docs of `refill(from:)`, `word(at:)` and `seek`: 8 bytes are readable at
  `base + next`. A decoder gets that from its own staging or slack. RAR5 stages its input, and bzip2 checks
  `end - next >= 8` before taking the unchecked path. `refill(from:count:)` reads nothing at or past
  `base + byteCount`.
- **`read` covers 0–56.** It is written `(bits >> 1) >> (63 - n)` for MSB, so 0 needs no branch. It is right for
  0–63 but wrong for 64. Only 0–56 are guaranteed valid after a refill, so the docs say 0–56. `peek` covers 1–56,
  because an MSB shift by 64 is masked to 0.
- **The bit order is a type** [V]. Every `Order.*` call specializes away: Tools/calls finds no witness or metadata
  calls in the hot functions (below). Inside generic code, compare orders with a `switch`, never with `==`: the
  derived `==` of another module's frozen enum is a call (LESSONS).
- **The stored properties are public and mutable** [J]. RAR's stage rewinds `next`, and bzip2's load-ahead calls
  `refill(with:)` with a word it read earlier. A struct that hid them would need those operations as API. The docs
  state the invariant (`count` is 0–63) instead.
- **`refillSlowly` is generic and `@inline(never)`.** It is specialized into the client, out of line, and takes and
  returns values, so the fast path's state stays in registers. This is BZip2Bits' existing shape (:1130) [V]. The
  probe binary shows `specialized static BitRegister.refillSlowly` called only from bzip2's careful paths, as
  `BZip2Bits.refillSlowly` was.

### Adoption (in this order)

**1a. RAR5** (BytesCompression, internal).

- Replace `struct RARBits` (`RARHuffman.swift:217-275`) with `typealias RARBits = BitRegister<MostSignificantBitFirst>`.
- Rename at the call sites: `refill(_:)` becomes `refill(from:)`, and `seek(to:_:)` becomes
  `seek(toBitPosition:from:)`. The probe kept two forwarding methods in an extension instead. The implementation
  should rename the call sites and drop the typealias.
- The sites are every `bits.refill`, `bits.seek`, `bits.read`, `bits.peek` and `bits.consume` in
  `RAR5Decoder.swift`: readTables :555-640, decodeFast :691-833, alignSymbol :837, decodeOne :861-990, readFilter
  :1082, and the stage :483.

**1b. bzip2** (BytesCompression, internal).

- `BZip2Bits` (`BZip2Decoder.swift:1080-1173`) keeps `input` and `end` and stores `var register:
  BitRegister<MostSignificantBitFirst>`.
- Its `refill` becomes `register.refill(from: input, count: end - input)`. Its slow path becomes the register's.
- `nextWord`/`refill(with:)` (the load-ahead) map to `word(at:)`/`refill(with:)`.
- Users outside BZip2Decoder.swift: `BZip2Streaming.swift:207, 254, 272, 325-369, 378` (including a skip extension)
  and `BZip2Blocks.swift:142, 222`. The probe forwarded `bits`, `count` and `next` as computed properties, so those
  files didn't change. The implementation can keep the forwarders or rename the sites [J].

**1c. Not adopting** [J]. The reasons are in the source [V]:

- **DEFLATE `FastBits`.** Consume subtracts a whole table entry from `left`, so only its low 6 bits are a count
  (libdeflate's trick). An exact-count register can't do that without an extra mask on every symbol. The earlier
  review said to leave it alone, and this agrees.
- **HPACK `BitState`.** It has the same whole-entry subtraction (`count &-= UInt64(entry)`, :324). Its end word is
  padded with ones (HPACK's EOS padding), not zeros. HTTPBytes would gain nothing.
- **LZW.** Its tail loop stops at the input's end without padding, because it streams. Only `refill(with:)` would
  fit, which saves three lines. Not worth a dependency on a new type in its loop.
- **`BitBuffer`.** It doesn't wrap the register:
  - Its order is a run-time value, and the register's is a type. Wrapping would mean a generic `BitBuffer`, which
    breaks every user: Brotli's hot loop, DEFLATE's careful path, LZFSE and Zstd.
  - LESSONS found that fixing BitBuffer's order at compile time saved nothing, because the stored order folds.
  - Its refill is checked against its span and it is ~Escapable. Those are a different contract from the register's
    unchecked, caller-slack contract.
  - Leave it as it is.
- **Zstd's `BackwardBits`** (`ZstdEntropy.swift:130-140`). It reads backward from the end, so it is a different
  container. It shares only the `(bits >> 1) >> (63 - n)` read.

## 2. `HuffmanTable.CanonicalCode<Entry>` (Bytes, public)

### What it replaces [V]

- **RAR5's `RARCodeTable`** (`RARHuffman.swift:65-213`). `build` :117-173 fills the primary table index by index.
  `addPairs` :177-197. `decodeLong(_ next16:)` :203-212 uses the 16-bit `limits16`/`positions16` and the symbols
  sorted in code order.
- **bzip2's `BZip2Tables`** (`BZip2Decoder.swift:1181-1256`). `build` :1190 has a 10-bit primary of
  `length << 9 | symbol` that leaves out the end-of-block symbol. The limits are left-aligned to 32 bits in `UInt64`.
  `decodeSlowly` :1242 searches from length 1 and returns −1 for a place outside the alphabet.
- Bytes' `HuffmanTable.build` (`HuffmanTable.swift:164`, :263) is strict and isn't replaced. It throws on
  over-subscribed codes, builds subtables, and supports codes up to 16 bits. RAR's and bzip2's references accept
  any lengths: over-subscribed or incomplete codes decode as unrar's `MakeDecodeTables`/`DecodeNumber` and libbzip2's
  `GET_MTF_VAL` decode them. `test_read_format_rar5_bad_tables.rar` (libarchive) depends on that.

### API

This is `staging/HuffmanCanonical.swift` as probed (v3b).

```swift
extension HuffmanTable {
    @frozen public enum OutOfRangeCodes: Sendable {
        case unrarCompatible   // a place past the symbols decodes as place 0 (DecodeNum zero-filled: sorted[0])
        case invalid           // valid == false (bzip2: -1)
    }

    /// A canonical code read most significant bit first, for any lengths.
    /// Layout at `base`: 32 `UInt64` limits (by length; a 32-bit left-aligned code past every code of that length or
    /// less), 32 `Int` offsets (place − code, by length), then `symbolCount` entries in code order (places past the
    /// used symbols hold `entry(0)`).
    @frozen @safe
    public struct CanonicalCode<Entry: BitwiseCopyable> {
        public let base: UnsafeMutableRawPointer
        public let symbolCount: Int
        @export(implementation) public static func byteCount(symbolCount: Int) -> Int   // 512 + stride × n, rounded to 64
        @unsafe @export(implementation) @inline(__always)
        public init(_ base: UnsafeMutableRawPointer, symbolCount: Int)

        /// Limits, offsets, entries; then `primary` (`1 << primaryBits` entries, indexed by the next bits MSB-first):
        /// each code of up to `primaryBits` bits fills its run with `withLength(entry, length)`, the rest is `long`.
        @export(implementation)
        public func build(lengths: UnsafePointer<UInt8>, maximumLength: Int,
                          primary: UnsafeMutablePointer<Entry>, primaryBits: Int, long: Entry,
                          entry: (_ symbol: Int) -> Entry, withLength: (_ entry: Entry, _ length: Int) -> Entry)

        /// The code at the start of `window` (next bit in bit 63), searching lengths from `firstLength`; past every
        /// limit below `maximumLength`, a code is `maximumLength` bits (unrar's clamp).
        @export(implementation) @inline(__always)
        public func decode(_ window: UInt64, from firstLength: Int, maximumLength: Int,
                           outOfRange: OutOfRangeCodes) -> (entry: Entry, length: Int, valid: Bool)
    }

    /// Joins two symbols' codes into one entry of any primary lookup indexed by `bits` bits in `Order`.
    /// Docs carry the rule: a decoder must split a pair wherever its reference checks something between two symbols
    /// (an output limit, a block's end), decoding the first alone there (LESSONS 2026-12-10).
    @export(implementation)
    public static func addPairs<Entry: BitwiseCopyable, Order: StaticBitOrder>(
        _ primary: UnsafeMutablePointer<Entry>, bits: Int, order: Order.Type,
        single: (Entry) -> (symbol: Int, length: Int)?, firstOf: (Entry) -> (symbol: Int, length: Int)?,
        pair: (_ first: Int, _ firstLength: Int, _ second: Int, _ secondLength: Int) -> Entry)
}
```

How the build works, as measured (each part is load-bearing; see the variants table):

1. Count the lengths (`& 31`). One precondition covers all lengths over the maximum, instead of a check per symbol.
2. One loop over lengths 1…maximum sets the limits and offsets and the start of each length.
3. Fill the places past the used symbols with `entry(0)`. Then place each used symbol's `entry(symbol)` at its
   length's next place. The entries are in code order, so no separate sorted array is needed.
4. **Fill the primary table by code runs.** For each length up to `primaryBits`, each code fills
   `1 << (primaryBits − length)` entries with one `update(repeating:count:)`. Then fill the rest with `long`. A
   primary place is always a used symbol's: a length's codes are `counts[length]` from its first. So the
   out-of-range policy only matters in `decode`.
5. `decode` computes `place = offsets[L] + next32 >> (32 − L)`. With `offsets[L] = start_L − first_L`, this equals
   unrar's `positions[L] + (next16 − limits[L−1]) >> (16 − L)` [V by the differential]. The limits are `UInt64`
   because an over-subscribed RAR code's left-aligned limit reaches about 2^39.
6. With `.invalid`, the clamp at the maximum plus the range check reproduces bzip2's "no length found → −1". Past
   the last limit, the place is at least the total, which is the alphabet size.

**`addPairs` is separate from `CanonicalCode`.** It works on any primary lookup in either order, so a codec whose
table comes from `HuffmanTable.build` can use it too. RAR's pairs go through it with RAR's closures, which keep RAR's
pair rules: literals only, and the split at `position + 1 == limit` stays in `decodeFast`.

**`entry`/`withLength`** keep the entry layouts per codec:

- RAR: `RAREntry.raw | length`, kinds in bits 5–7.
- bzip2: `length << 9 | symbol`, with 0 for the end-of-block symbol, so the primary leaves it out and the slow path
  finds it.

### Adoption

**2a. RAR5.**

- `RARCodeTable` becomes a thin wrapper over a `CanonicalCode<UInt32>` plus its primary.
  - `build(lengths:pairs:entry:)` calls `canonical.build(… entry: { entry($0).raw }, withLength: { $0 | UInt32($1) })`.
  - When `pairs` is set, it also calls `HuffmanTable.addPairs(… order: MostSignificantBitFirst.self …)` with RAR's
    closures.
  - `decodeLong` becomes `decodeLong(_ window: UInt64) -> RAREntry`, using `canonical.decode(window, from: bits + 1,
    maximumLength: 15, outOfRange: .unrarCompatible)`.
- The nine call sites change from `decodeLong(UInt32(truncatingIfNeeded: bits.peek(16)))` to
  `decodeLong(bits.bits)`: `RAR5Decoder.swift:597, 726, 756, 800, 841, 892, 909, 932, 958`.
- `Layout` (:103-115) gets the new per-table sizes from `CanonicalCode<UInt32>.byteCount(symbolCount:)`.

**2b. bzip2.**

- `BZip2Tables.stride` becomes `primarySize + CanonicalCode<UInt16>.byteCount(symbolCount: 258)`, and
  `BZip2Workspace` (:1393-1400) follows.
- `build` uses `entry: { UInt16($0) }`, and `withLength` gives 0 for the end-of-block symbol.
- `decodeSlowly` uses `decode(window, from: 1, maximumLength: 20, outOfRange: .invalid)` and maps `valid == false`
  to −1.

**Not adopting** [J]:

- DEFLATE, Brotli and LZFSE keep `HuffmanTable.build`. They are strict by their specs and LSB-first, and they use
  subtables. `CanonicalCode.decode` is MSB-only.
- Zstd's double-symbol tables stay libzstd's `buildDoubleTable` (`ZstdHuffmanDouble.swift`). It builds pairs
  directly, which a post-pass can't match for Zstd's 11-bit tables. No probe; libzstd's design.
- HPACK's table is generated, static and complete.

### Measurements [V]

These are in-process instruction counts: the minimum of 2–3 rounds, one decode each. Outputs were identical
everywhere (same sizes and CRCs).

| Input | Before | After (register + v3b) | Δ |
|---|---|---|---|
| RAR5 VTK | 8,425,164,099 | 8,247,997,742 | −2.10% |
| RAR5 sg2 (7 volumes) | 36,177,585,257 | 35,117,528,528 | −2.93% |
| RAR5 Braid | 208,231,554 | 189,801,457 | −8.85% |
| RAR5 zeros (4.5 GB) | 2,114,186,788 | 2,112,027,261 | −0.10% (see the note) |
| bzip2 dickens | 638,989,516 | 638,634,026 | −0.06% |
| bzip2 mozilla | 3,094,610,456 | 3,094,046,753 | −0.02% |
| bzip2 samba | 1,010,946,793 | 1,010,923,132 | −0.00% |
| bzip2 x-ray | 636,493,732 | 636,422,490 | −0.01% |
| bzip2 xml | 171,709,317 | 171,692,975 | −0.01% |
| bzip2 JSON 121,857 B | 3,986,432 | 3,985,493 | −0.02% |
| bzip2 JSON 1,640 B | 90,460 | 89,726 | −0.81% |

Zeros is noisy in this counter. Two interleaved reruns gave before 2,137,220,044 and 2,114,978,758, and after
2,112,027,261 and 2,112,031,505. One after run read 2,348,876,642, an outlier. The likely cause is kernel page-fault
work on 4.5 GB of output, which `ri_instructions` counts [J]. Judge zeros by its interleaved runs.

The variants show why the build's shape is specified (Δ against before):

| Variant | VTK | sg2 | Braid | bzip2 xml | JSON 1,640 B |
|---|---|---|---|---|---|
| v1: per-index primary fill, a separate per-symbol sorted loop, a per-symbol precondition, generic pairs | +0.96% | +1.83% | +4.95% | +0.23% | +49.1% |
| v1 tables with RAR's own pairs pass | +0.30% | +0.48% | +1.35% | — | — |
| v2: entries kept in code order, cheaper generic pairs (still per-index fill) | +0.25% | — | +1.17% | +0.25% | +48.8% |
| v3: fill by code runs (a store loop) | −2.08% | −2.80% | −8.61% | −0.00% | +0.94% |
| **v3b: runs with `update(repeating:count:)`** | **−2.10%** | **−2.93%** | **−8.85%** | **−0.01%** | **−0.81%** |
| The register alone (v1 tables, `RARBits` against `BitRegister`) | equal: 8,506,866,300 against 8,506.3 M | | | | |

Findings:

- **RAR's per-index fill is where the time went** [V]. RAR's current build fills the 11-bit main table by computing
  each index's code, so a table read cost tens of thousands of instructions. sg2 has 31,546 table reads, and Braid is
  small, with many tables relative to its output. The gain belongs to the run fill. A RAR-only rewrite would get the
  same gain. Sharing is what makes it reusable, not what makes it fast.
- bzip2 already filled by spans, so it gains little. Its per-index v1/v2 fill cost about 7 K instructions per table
  (14 instructions × 1,024 entries, against the old vectorized span fills) [V].
- The gate (±0.5%, or don't adopt) is met with room to spare for every row.

### Codegen [V]

On the after binary (`tree-b/BytesCompression/.build/release/BitsDriver`):

- **Tools/calls** on `RAR5Decoder.decodeFast|decodeOne|readTables` and `BZip2Stream.decodeSymbols|`
  `decodeGroupCarefully|readTableBody|BZip2Tables`, with callees `BitRegister|CanonicalCode|addPairs|StaticBitOrder|`
  `metadata|witness table for|InlineArray`, finds only:
  - `specialized static BitRegister.refillSlowly`: 3 calls from readTableBody and 1 from decodeGroupCarefully. These
    are the same out-of-line slow path as before (`BZip2Bits.refillSlowly`, 3 + 1).
  - `InlineArray.init(repeating:)`'s closure: 2 calls in `BZip2Tables.build` (also 2 before) and 1 in readTables.
    readTables had 11 before, and `RARCodeTable.addPairs()` was called out of line; now it is inlined.
- So `decode` (`@export(implementation) @inline(__always)`), `build`, `addPairs`, the closures, and every register
  member inline across the module boundary under Swift 6.4.4. The task required `decodeLong`'s inlining in
  particular: it saved 1.5 G on sg2 when it was made `@inline(__always)`. sg2 is −2.93% here, so it held.
- **Tools/loops:** `RAR5Decoder.decodeFast()` loop 1 went from 549 to 528 instructions. Its verdict is unchanged
  (`vector128+calls`, the calls being copyFar and the error path, as before). `BZip2Stream.decodeSymbols` went from
  227/181 to 220/175 (`vector128+lane-moves`).
- objdump: decodeFast's literal path is identical before and after. The long-code path does
  `lsr #32; ldr x; cmp` (64-bit limits) where it did `lsr #48; ldr w; cmp`.
- Bytes now emits unused public accessors and metadata for the new types. They are small, and nothing calls them.
- The clone's debug build with tests (`swift build --build-tests`, SwiftPM's default `-enable-testing`) succeeds with
  no warnings, so the generic public types don't hit swiftlang/swift#90225 [V].

### Correctness checked by probe [V]

- **`equiv/`** compares the old RAR and bzip2 builders, copied verbatim, against the new build on random code
  lengths. The lengths are uniform random (mostly over-subscribed), Kraft-complete from random shortening,
  incomplete, all one length, single, or none.
  - RAR: 6,000 tables in 6 shapes, including the 306-symbol main table with pairs. Every primary entry matched, and
    so did every 16-bit window the primary marks long (393 M windows).
  - bzip2: 3,000 tables, alphabets of 3–258. Every primary entry matched. All 2^20 windows were compared on a
    quarter of the tables, and 65,536 random windows on the rest (934 M in all), including the −1 results.
  - Everything was identical.
  - The comparison holds under `decodeLong`'s precondition: the window's code is longer than the primary's bits,
    which every call site ensures. Outside it the two return different garbage. The first probe run, which
    compared every window, showed that.
- **Test suites on the clone** (`BULK_TESTS=1 swift test -c release`, RAR5/RARFilter/BZip2/streaming/header-cut/
  stream-end/one-shot/error-vocabulary filters): 92 tests, all passed except `RAR5DecoderBulkTests.allSamples`.
  - It had 2 issues: libarchive's `test_read_format_rar5_failed_table_{nonsolid,solid}.rar` reported as "mismatch".
  - The before clone fails identically (`tests-before.log`), with the same counts: 547 ok, 2 mismatch.
  - The cause is the clone's symlinked `TestData`. The survey's relative names lose `/libarchive-test`, so
    `knownCorrupt` doesn't match. In the repository these two count as "corrupt, as unrar finds".
  - `truncatedEverywhere`, the crafted tests (including `pairAtTheWriteBorder`) and bzip2's corrupt-table tests
    passed.

### Tests to add

- **Bytes, `CanonicalCodeTests`:**
  - A differential against reference ports of unrar's `MakeDecodeTables`/`DecodeNumber` and libbzip2's
    `hbCreateDecodeTables`/`GET_MTF_VAL`, written in the test over `UInt32` entries. The old builders are internal
    to BytesCompression, and tests import plainly.
  - Lengths: random, over-subscribed, incomplete, empty, single, all at the maximum, and lengths past the maximum
    (a precondition: `#expect(processExitsWith:)`).
  - Check every primary entry and every long window. Run maximum lengths of 15 and 20, primary bits of 7–11, and
    symbol counts of 1–306.
  - The fast form keeps the edge cases. The sweep goes in a `.bulk` suite.
- **`addPairs`:**
  - MSB and LSB primaries, compared with a brute-force reference that decodes two symbols one at a time.
  - The LSB branch was not exercised by any probe. RAR is MSB.
- **`BitRegisterTests`:**
  - Both orders, against a bit-at-a-time reference: `read(n)` for every n of 0–56 at every bit offset of the first 64,
    and `peek`, `consume`, `position`, `alignToByte` and `seek(toBitPosition:from:)`.
  - `refill(from:count:)` at every `byteCount` from 0 to 16 and every `next`, with zeros past the end.
  - A guard-page test (the pattern of `Bytes/Tests/BytesCryptoTests/GuardPageTests.swift`, moved to
    BytesTestSupport if it isn't there) showing that `refill(from:count:)` reads nothing past `byteCount`.
- **RAR5 and bzip2:** the existing suites, as run above. Add one RAR5 stream whose tables are over-subscribed and
  decode through the long path (`RAR5StreamBuilder` can write any lengths) as a fast-set regression for the
  `.unrarCompatible` clamp. bad_tables is in the bulk set only.

### Risks

- **Cross-module inlining could be declined** by a later compiler. That is the cost the task warns about:
  `decodeLong` out of line once cost 1.5 G on sg2.
  - Guard: make the Tools/calls check above part of the implementation's verification. Exit 1 means none of the
    callees were found.
  - Fallback: `@inline(always)` on `decode` and the register's refill/read (the guaranteed form AGENTS names).
- **Default cross-module optimization is load-bearing** (LESSONS). The closures passed to `build`/`addPairs` inline
  only because the generic body is exported. Keep `@export(implementation)` on them, never `@usableFromInline`
  alone.
- **unrar parity rests on two quirks.** The zero-filled `DecodeNum` past the used symbols is represented by
  `entry(0)` at places in [total, symbolCount). The clamp to 15 bits is the other. The differential covers both;
  bad_tables covers them end to end.
- **Workspace layouts change.** The RAR `Layout` and `BZip2Workspace` strides grow: about 512 bytes of header per
  table, minus the old 16-bit arrays. Both allocate from `byteCount`, so there are no hand sizes, but the review
  should check both strides.
- **The read range is documented as 0–56** [V by listing the sites]. No RAR5 or bzip2 read is wider:
  - The widest are bzip2's 48-bit block and end magic (`read(48)` ×3) and its 32-bit CRCs.
  - RAR splits wide distance extras (`read(high &- 32)`).
  - A future caller that reads 57–64 bits gets wrong bits without a trap. The docs must say so, and a debug-only
    `assert(n <= 56)` costs nothing in release [J].
- **`@safe` on `CanonicalCode`** declares its methods safe because the `@unsafe init` carries the precondition: `base`
  must hold `byteCount(symbolCount:)` bytes for as long as the value is used. A reviewer may prefer
  `@unsafe` methods [J].
- **`lengths` is an `UnsafePointer<UInt8>`**, matching both callers' workspace memory. A `Span<UInt8>` would be
  safer public API. The build isn't per-symbol hot, so it would likely cost nothing, but that is **not probed** [J].
- **The numbers come from the scratch driver,** not package-benchmark. The baselines' histograms show sg2 as "36 G",
  too coarse for ±0.5%.
  - The implementation should save `bits-before`/`bits-after` baselines and compare them with `Tools/bench-table`
    (4 significant digits resolve the 2–9% here).
  - Keep the driver's counts in `RESULTS.md` for the bzip2 rows that move less than 0.1%.
- **Public API in Bytes** for a codec-level primitive. When `HuffmanCodeBuilder` moved into Bytes, each Brotli
  stream cost +2K (LESSONS). Here the measured effect is a gain, and the code lives in one module because both
  codecs specialize it.

## 3. `LZRingWindow`: no [J]

The evidence:

- **One user.** The window lives in `RAR5Decoder.swift`:
  - the window with `maximumMatch + 64` bytes of slack (:119, reserved at :263);
  - `wrapUp`/`wrapDown`/`atWriteBorder` :317-324;
  - `copyFar` :849 `@inline(never)`;
  - `copy` :993, history/restore :1029-1039, `copySlowly` :1043 and `zeroFill` :1062.
  - The copies are already static `@inline(__always)` functions that take values. `copy`'s comment records why: as a
    method it took a copy of the 264-byte decoder. An extracted type would have to keep exactly that shape, so the
    extraction would only move code [V].
- **RAR5's rules are its own** [V]:
  - Window sizes are fractional (any multiple of the dictionary unit), so positions wrap by comparison, not by mask
    (:317-319).
  - Before the first wrap, reads behind the start see zeros (`zeroFill`, `windowDone`).
  - Pairs and matches stop at `maximumMatch` (0x1004, :78) from the window's end and the write border.
  - The 16-byte history is saved and restored around the copy-out.
- **The other windows here differ** [V]:
  - Streaming LZMA chose a flat sliding window on purpose. A circular one "would cost the fast loop a wrap check on
    every match" (`LZMAStreaming.swift:6-9`).
  - Zstd handles its wrapped window in out-of-line careful paths (`ZstdDecoder.swift:24-27`).
  - DEFLATE, Brotli and LZ4 decode into the caller's output with slack.
- **Likely future users don't fit either** [J]:
  - RAR 1.5–4.x has power-of-two windows, so it would mask.
  - LZX and Quantum (CAB, CHM) aren't implemented, and from memory libmspack rejects matches that cross the window's
    start rather than zero-filling.
  - Designing the type from one user would bake in RAR5's choices.
- **Benefit: none measurable.** The risk is the 264-byte copy coming back through a method on a struct.

**When a second user arrives** (RAR 4 is the likely one), extract from both. The shared part would be the static
copy kernels taking values, `(window, position, length, distance, windowSize, safeWindow, windowDone) -> position`,
plus a wrap policy (mask or compare) as a type parameter, the same way `Order` works for the register. Tools/calls on
the decode loop must show no copy of the decoder (`outlined copy`, `memcpy` of its size).

## 4. The test writer side

### 4a. `RAR5StreamBuilder` keeps its own writer [J]

The earlier plan (`Archive-Shared-Plan-2026-12-10.md`, 6h) said: "RAR5StreamBuilder.write (:56-62) should use a
BytesWriter". On a closer look that doesn't fit [V]:

- `GenericBytesWriter.write(_:bitCount:)` (`BytesWriter.swift:516`) does write MSB-first with `.mostSignificantFirst`.
- But the writer is ~Escapable over a span of fixed capacity, and it throws `insufficientCapacity`.
- `RAR5StreamBuilder` (`BytesCompression/Tests/BytesCompressionTests/RAR5StreamBuilder.swift`) is a value that grows
  `bytes` across many `mutating` calls (`writeTables`, `emit`, the builders' symbol methods). Using the writer would
  mean either:
  - restructuring every builder into one closure over a pre-sized buffer, with sizes guessed up front; or
  - a writer per call, which loses the bit position between calls.

So keep the builder's writer, but replace its bit-at-a-time loop (:57-62) with the same append-word idiom as Deflate64Tests'
`LSBWriter` (`Deflate64Tests.swift:430-450`): an MSB `bits`/`count` pair flushed a byte at a time. That is about 8
lines. It is a test, so it isn't measured. This revises 6h, and the review should treat it as a reversal.

### 4b. Non-reversed canonical codes: `package canonicalCodewords(_:_:reversed:)` [J]

- `HuffmanCodeBuilder` is internal (`HuffmanCodeBuilder.swift:9`). Its `canonicalCodewords` (:206) emits only
  bit-reversed codes (`reversed` :242), for DEFLATE's encoder (`DeflateCompressor.swift:83, 86`).
- Two tests hand-roll canonical codes:
  - `RAR5StreamBuilder.canonical` (:41-54) needs MSB codes in unrar's order.
  - `Deflate64Tests` computes non-reversed codes (`canonicalCodes`, around :593) and then reverses each one bit by bit
    in `LSBWriter.code` (:446-452).
- Proposal:
  - Make the type `package`, and add `reversed: Bool = true` to `canonicalCodewords`. The encoder's calls stay as
    they are.
  - Both tests call it: RAR5 with `reversed: false`, and Deflate64 with `reversed: true`, which drops its reversal
    loop.
  - Members of a `package` type keep `@inlinable`/`@usableFromInline` (swiftlang/swift#90225).
- Native7z's `CraftedTests.swift:52-58` is in another package and can't use a `package` API. It keeps its writer.
- This is optional. If the reviewer finds two test users too few, drop it, as 6h suggested.

## Order of work

1. **Bytes:**
   - Add `BitRegister.swift` and the `CanonicalCode` extension in `HuffmanTable.swift` or a new
     `HuffmanCanonical.swift`, with the tests in section 2. Run Bytes' fast set.
   - Check the DocC links (Bytes' catalog gets a "Bits" topic entry for `BitRegister` and `CanonicalCode`).
2. **Before baselines:** `swift package --disable-sandbox benchmark baseline update bits-before --filter
   '.*(RAR5|BZip2|bzip2).*'` in BytesCompression, then `Tools/slim-baselines BytesCompression`.
3. **RAR5 (1a + 2a):**
   - Run Tools/calls and Tools/loops as in the Codegen section.
   - Run the RAR5 fast suites, then `BULK_TESTS=1 swift test -c release --filter 'RAR5|RARFilter'` and NativeRar's
     suites.
   - Take the `bits-after` baseline and compare with `Tools/bench-table BytesCompression bits-before bits-after`. The
     gate is ±0.5% of instructions, or better.
4. **bzip2 (1b + 2b):** the same checks, plus the streaming and block suites.
5. **4a and 4b**, then the whole sets, `swiftformat .`, `swift build --build-tests` in Bytes and BytesCompression,
   and the RESULTS.md rows.
6. **The lessons** go in LESSONS.md under 2026-12-10:
   - Filling a primary table by code runs instead of by index saved RAR5 2–9%.
   - A shared table builder's shape decides its cost (the variants table).

The implementation should run its own adversarial review: this is new public API, unsafe code, and a hot loop's
restructuring.

## Outcome (2026-12-11)

Implemented with the review's amendments, which override the sections above:

- **Names** follow `BitBuffer`: `StaticBitOrder` (requires only `bitOrder`; the primitives switch on it in an
  extension, which folds), `MostSignificantFirst`, `LeastSignificantFirst`; `peek(bitCount:)`, `consume(bitCount:)`,
  `read(bitCount:)`, `bitCount`, `nextByte`, `bitPosition`, `alignToByte()`; `refill(from:byteCount:)`,
  `refill(from: UnsafeRawPointer)`, `word(at:)`, `seek(toBitPosition:from:)` are `@unsafe`; `refill(from: RawSpan)` is
  safe and checked. The slow refill stops at 56–63 bits, never 64. `OutOfRangeCodes` is `.firstPlace` (unrar) and
  `.invalid` (libbzip2: bounded by the used symbols, `offsets[0]`, and by the view's count).
- **No public `addPairs`**: RAR keeps its pair pass, private.
- **`CanonicalCode`'s preconditions**: 1–65,536 symbols, maximum length 1–24, entries aligned to at most 8 (init);
  raw lengths checked before masking (build); `firstLength` within the code (decode). Tools/calls: all fold at the
  call sites, so `decode` stayed safe.
- **4a** done (the builder's writer appends a word, flushing bytes); **4b** not done: it changes the DEFLATE encoder's
  codeword path for two tests' convenience, which would need its own measurement. **3**: no `LZRingWindow`; when to
  extract it is in LESSONS.md, 2026-12-11.

Measured (`BytesCompression/RESULTS.md`, 2026-12-11): whole-decode instructions RAR5 VTK −2.67%, sg2 −3.85%, Braid
−11.8%, zeros −0.15%; bzip2 −0.01% to −0.04%, JSON 1,640 B within its ±0.07% spread. NativeRar's Verify-solid −2.5%
(mallocs unchanged, 12), Verify-7volumes 37 → 36 G. The probes had measured −2.10 / −2.93 / −8.85%.

Tests added: `BitRegisterTests` (every offset and count both orders, checked refills against raw ones at every size
and start, at a guard page, a slow refill then a word), `CanonicalCodeTests` (unrar's and libbzip2's decoders
ported, every window for the shapes the review asked for, a bulk sweep of random lengths), `RAR5CraftedTests`
(an over-subscribed main table and a code past the used symbols, against `unrar t`/`p -mt1`), `BZip2CraftedTests`
(over-subscribed and incomplete tables end to end against libbzip2, unassigned codes rejected where they're read).
`GuardedRegion` moved from BytesCryptoTests to BytesTestSupport for the register's guard-page test.

The implementation's review found one real hole: `.invalid` trusted the used count in memory, so a view of fewer
symbols than its build (or memory no build wrote) could read past its entries. It's now bounded by the view's count
too (a test builds 40 symbols and decodes through a 1-symbol view); entry alignment got a precondition, the register's
out-of-contract behavior is documented, and the guard-page test now checks the LSB values.
