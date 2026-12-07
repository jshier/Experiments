# Bytes and swift-binary-parsing: performance, and what swift-binary-parsing could change

A comparison of two Swift libraries for reading binary data on the same work:

- **[swift-binary-parsing](https://github.com/apple/swift-binary-parsing)**: Apple's library, `ParserSpan`.
- **Bytes**: this repository's library, `BytesReader`, `@BinaryRecord`, `BytesWriter`, and related types.

It is written for swift-binary-parsing's authors. It covers:

- Where Bytes is faster, and why, from the generated code.
- A patched copy of swift-binary-parsing that applies those reasons. It closes most of the gap, and ties Bytes on
  the zip directory's fixed-size records and on building an array of integers.
- A list of changes, ordered by what they buy.
- What Bytes changed after the first version of this comparison: the patch had passed Bytes in two rows, and the
  reasons were in Bytes (sub-spans that lost their constant length, and no in-place bulk read).

Every number here is measured. The patch is `Patches/swift-binary-parsing-tuned.patch` (161 lines added, 34 removed, all
in `Sources/BinaryParsing`), and it passes swift-binary-parsing's own 65 tests.

**Contents**

1. [Setup](#setup)
2. [Results](#results)
3. [What upstream's #74 changed](#what-upstreams-74-changed)
4. [Why Bytes is faster, and the fix for each](#why-bytes-is-faster-and-the-fix-for-each)
5. [Where the examples lose time outside the library](#where-the-examples-lose-time-outside-the-library)
6. [Robustness findings](#robustness-findings)
7. [Where swift-binary-parsing is as fast or faster](#where-swift-binary-parsing-is-as-fast-or-faster)
8. [Recommendations, in order](#recommendations-in-order)
9. [What Bytes changed after the first comparison](#what-bytes-changed-after-the-first-comparison)
10. [Reproducing](#reproducing)

## Setup

| | |
|---|---|
| Machine | Apple M3 Ultra (24 performance and 8 efficiency cores), 256 GB, macOS 27.2.1, idle (load under 4) |
| Compiler | Swift 6.4.4 (Xcode 27.3, 27C5035i), `-c release`, the packages' default settings |
| swift-binary-parsing | `main` at [`b98530d`](https://github.com/apple/swift-binary-parsing/commit/b98530d677cbc5e55fa07362e10ead062adc2ab0) (2026-11-19), and the 0.0.4 tag for comparison |
| Bytes | this repository at `3426f29` (2026-12-05) with the changes [below](#what-bytes-changed-after-the-first-comparison) (2026-12-06) |
| Harness | [package-benchmark](https://github.com/ordo-one/package-benchmark) 1.40: median wall-clock time, retired instructions, mallocs; 100 iterations or one second per benchmark, 3 warm-up iterations |

Each comparison runs the same work, and tests check that both sides produce identical output (`swift test`, 18 tests).
The work comes in two kinds:

- **Our parsers ported to `ParserSpan`**:
  - a zip central directory (2,000 entries, about 170 KB);
  - runs of big-endian integers (768 KB of 32- and 24-bit values);
  - an MQTT 5 PUBLISH stream (10,000 packets, 2.2 MB).
- **swift-binary-parsing's six example parsers ported to Bytes**: QOI, LZ4, ELF, PNG, PCAPNG, and binary property lists.
  - The examples are benchmarked as published, copied with only their types renamed (`Sources/Workloads/Example*.swift`).
  - Each port builds the example's own result types, so both sides allocate the same objects (identical malloc counts,
    except PNG's, below).
  - For the two decoders, QOI and LZ4, there are also "same algorithm" ports in which only the reading library differs.
    Both write their output with Bytes' `BytesWriter`, since swift-binary-parsing has no output side.

**About the times:**

- Times are medians in microseconds; instructions are medians too.
- Instruction counts are deterministic (identical in every run here). Times move 5–10% between runs, so a time ratio
  under about 1.1 is a tie.
- Rows near 1–2 µs are at the timer's resolution: read their instruction counts.

## Results

### Same work, only the library differs

Times and instructions from one run (`bpc-1206-final`). "×" is swift-binary-parsing's value over Bytes': above 1,
Bytes is faster. The "patched" columns come from the run against the patched copy of `main` (`bpc-1206-final-tuned`),
each against Bytes' row in that same run.

| Workload | Bytes | `ParserSpan` (main) | × time | × instr. | Patched `ParserSpan` | × time | × instr. |
|---|---|---|---:|---:|---|---:|---:|
| Zip directory, field by field | 8.6 µs, 263 K | 17 µs, 419 K | **1.97** | 1.59 | 9.5 µs, 275 K | 1.08 | 1.05 |
| Zip directory, each 46-byte header as a sub-cursor | 6.4 µs, 143 K | 12 µs, 317 K | **1.87** | 2.21 | 6.9 µs, 147 K | 1.00 | 1.03 |
| Zip directory, header checked once (Bytes `@BinaryRecord`; `ParserSpan` `_checkCount` + `_unchecked:`) | 6.9 µs, 143 K | 15 µs, 299 K | **2.18** | 2.09 | 6.3 µs, 155 K | 0.96 | 1.08 |
| `UInt32` big-endian, summed per value | 10 µs, 198 K | 10 µs, 198 K | 1.00 | 1.00 | 10 µs, 198 K | 1.00 | 1.00 |
| `UInt32` big-endian into an array (Bytes `read(_:_:count:)`; `Array(parsing:count:)`) | 14 µs, 127 K | 348 µs, 2,757 K | **25** | 22 | 14 µs, 140 K | 1.00 | 1.10 |
| The same, Bytes appending in `forEach` (for comparison) | 75 µs, 2,363 K | 348 µs, 2,757 K | **4.6** | 1.17 | 14 µs, 140 K | 0.18 | 0.06 |
| 24-bit big-endian, per value (`Byte3`; `byteCount: 3`) | 56 µs, 1,427 K | 172 µs, 4,458 K | **3.07** | 3.12 | 95 µs, 2,885 K | 1.73 | 2.02 |
| MQTT PUBLISH stream | 151 µs, 2,900 K | 246 µs, 4,076 K | **1.63** | 1.41 | 175 µs, 3,193 K | 1.14 | 1.10 |
| LZ4 `swift-help` (10.6 MB out), same algorithm | 3,543 µs, 45 M | 3,805 µs, 55 M | 1.07 | 1.22 | 3,742 µs, 53 M | 1.07 | 1.18 |
| LZ4 `tricolor.qoi` (22 KB out), same algorithm | 6.8 µs, 147 K | 7.8 µs, 184 K | 1.14 | 1.25 | 7.8 µs, 177 K | 1.17 | 1.20 |
| QOI `antelope.qoi` (1833×1222), same algorithm | 7,889 µs, 129 M | 7,574 µs, 130 M | 0.96 | 1.01 | 7,500 µs, 130 M | 0.95 | 1.01 |
| QOI `tricolor.qoi` (600×600, 98.5% runs), same algorithm | 174 µs, 4,567 K | 175 µs, 4,571 K | 1.01 | 1.00 | 174 µs, 4,571 K | 1.00 | 1.00 |

No row allocates differently on the two sides: zero mallocs in the integer, zip, and MQTT rows, one or two (the
output) in the rest.

### swift-binary-parsing's examples as published, against their Bytes ports

Same runs. The ELF ports' rows come from a run of the ELF rows alone (`bpc-1206-final-elf`), after the port went back
to appending in a loop (see [What Bytes changed](#what-bytes-changed-after-the-first-comparison)); the example's
numbers in that run are within 1% of the full run's.

| Example, input | Bytes port | Example (main) | × time | × instr. | Example on the patch | × time | × instr. |
|---|---|---|---:|---:|---|---:|---:|
| ELF `helloworld` (352 B, 32-bit) | 0.92 µs, 4,877 | 1.0 µs, 8,600 | 1.09 | 1.76 | 0.96 µs, 7,714 | 1.05 | 1.58 |
| ELF `swift-help` (10.6 MB, 64-bit: 9 program headers, 56 sections) | 0.92 µs, 9,013 | 2.0 µs, 29 K | **2.23** | 3.17 | 1.4 µs, 20 K | 1.55 | 2.17 |
| ELF `swift-help`, all 56 section names | 1.7 µs, 23 K | 2.5 µs, 37 K | **1.48** | 1.66 | 2.1 µs, 32 K | 1.27 | 1.40 |
| PNG `tiny.png` (10 KB, 7 chunks) | 1.5 µs, 18 K | 2.0 µs, 27 K | 1.40 | 1.50 | 2.0 µs, 27 K | 1.26 | 1.48 |
| PNG `tricolor.png` (31 KB) | 1.9 µs, 24 K | 2.3 µs, 33 K | 1.22 | 1.37 | 2.6 µs, 32 K | 1.29 | 1.37 |
| PNG `antelope.png` (4.6 MB, 281 IDAT chunks copied) | 80 µs, 1,382 K | 84 µs, 1,411 K | 1.05 | 1.02 | 81 µs, 1,405 K | 0.89 | 1.02 |
| PCAPNG `sample.pcap` (224 B) | 1.2 µs, 13 K | 1.3 µs, 16 K | 1.10 | 1.20 | 1.4 µs, 16 K | 1.13 | 1.20 |
| PCAPNG, 1,000 packets (746 KB, synthetic) | 195 µs, 4,090 K | 238 µs, 4,870 K | **1.22** | 1.19 | 219 µs, 4,563 K | 1.12 | 1.11 |
| BPList `sample.plist` (1 KB, 71 objects) | 4.5 µs, 80 K, 25 mallocs | 6.4 µs, 112 K, 35 mallocs | **1.40** | 1.40 | 5.8 µs, 104 K | 1.31 | 1.32 |
| BPList, 1,000 records (152 KB, 8,990 objects) | 1,199 µs, 22 M, 6,963 mallocs | 1,611 µs, 30 M, 8,985 mallocs | **1.34** | 1.36 | 1,433 µs, 27 M | 1.20 | 1.23 |
| QOI `antelope.qoi` | 7,254 µs, 111 M | 36,000 µs, 761 M | **5.0** | 6.9 | unchanged | | |
| QOI `tricolor.qoi` | 67 µs, 1,319 K | 4,370 µs, 104 M | **65** | 79 | unchanged | | |
| LZ4 `swift-help.lz4` | 2,517 µs, 47 M, 2 mallocs | 169,000 µs, 3,110 M, 706 K mallocs | **67** | 66 | unchanged | | |
| LZ4 `tricolor.qoi.lz4` | 6.8 µs, 156 K, 2 mallocs | 371 µs, 7,131 K, 2,397 mallocs | **55** | 46 | unchanged | | |

- The QOI and LZ4 examples lose almost all of their time outside the library, in how they build their output (see
  [below](#where-the-examples-lose-time-outside-the-library)). The "same algorithm" rows in the first table are the
  library comparison for those two.
- The BPList port now reserves its offset table and each array's elements exactly (`readArray`), where the example
  appends to an empty array: 22–29% fewer mallocs, part of the port's lead in those rows.
- PNG `antelope.png`'s patched-run times differ by 11% for nearly identical instruction counts: noise in a
  memory-bound row.

### In one paragraph

Where the work is reading fields, Bytes is 1.6–3.1× faster than `ParserSpan` on `main` (25× building an array of
integers), and the example parsers are 1.1–2.2× slower than their Bytes ports. Almost none of that is in
`ParserSpan`'s design. It comes from a handful of implementation details:

- calls that don't inline;
- per-site throw paths;
- a byte loop for odd widths;
- two copies of every read for a run-time byte order;
- a counted append loop.

Fixing them in about 160 lines brings the zip directory and `Array(parsing:count:)` level with Bytes (0.96–1.08× in
time). MQTT drops to within 15%, the examples to within 5–55%, and odd widths to 1.7×.

## What upstream's #74 changed

[#74](https://github.com/apple/swift-binary-parsing/pull/74) ("Use unchecked addition in the unchecked load function")
is the one hot-path change between 0.0.4 and `main`. Same benchmark binary otherwise, `bpc-1206-v004` → `bpc-1206-main`:

| Row | 0.0.4 | main | Change |
|---|---|---|---|
| Zip directory, field by field | 23 µs, 462 K | 17 µs, 420 K | −9.1% instructions, −26% time |
| Zip directory, sub-cursors | 13 µs, 325 K | 13 µs, 318 K | −2.2% |
| QOI `antelope.qoi`, same algorithm | 7,946 µs, 138 M | 7,639 µs, 130 M | −5.8% instructions, −3.9% time |
| MQTT PUBLISH stream | 254 µs, 4,198 K | 253 µs, 4,078 K | −2.9% instructions |
| ELF `helloworld` example | 8,751 | 8,631 | −1.4% |
| LZ4, same algorithm, `swift-help` / `tricolor` | 54 M / 179 K | 55 M / 184 K | **+1.9% / +2.8%** (not traced) |
| Everything else | | | within ±1% |

The trapping `+=` it replaced cost an `adds` and a `b.vs` per field. One remains in `seek(toRelativeOffset:)`, which
the patch also changes.

## Why Bytes is faster, and the fix for each

Each subsection gives:

- what the generated code shows (from the release benchmark binary, with `Tools/calls`, `Tools/loops`, and
  `objdump`);
- how Bytes avoids the cost;
- what the patch changes, and what that buys.

### 1. `sliceSpan(byteCount:)` and its relatives aren't inlined

In `main`, every `sliceSpan(byteCount:)` is a call to a specialized copy (44–48 instructions):

```asm
; specialized ParserSpan.sliceSpan<A>(byteCount:), the throw path first
sub   x9, x8, x19
cmp   x9, x0
b.ge  L3                                   ; enough bytes
bl    ParsingError.Status.insufficientData.getter   ; an out-of-line call for a constant
...
bl    _stdlib_isOSVersionAtLeastOrVariantVersionAtLeast   ; typed throw's availability check
bl    lazy protocol witness table accessor for ParsingError
bl    swift_willThrowTypedImpl
L3:
add   x3, x19, x0
cmp   x3, x19
ccmp  x8, x3, #0x8, ge
b.lt  L5                                   ; divide(at:)'s preconditions, already proven by the guard
...
L5:
brk   #0x1
```

- **Three things make the body too big to inline:**
  - The throw path calls `ParsingError.Status.insufficientData`, a public `static var` that isn't `@inlinable`, so a
    constant costs a call.
  - The availability check that every typed throw carries.
  - `divide(at:)` re-checks with two `precondition`s what the guard just proved.
- **What the call costs:**
  - The caller's cursor must live in memory across it: the zip loop stores and reloads it around each slice.
  - The slice's length is opaque to the caller, so a fixed-size slice's field checks can't fold.
- **The same applies to the others:** the zip and MQTT `ParserSpan` functions call `sliceSpan` at 2 sites each and
  `sliceUTF8Span` at 3.
- **`_divide(atByteOffset:)` is worse:**
  - It is `@usableFromInline` without `@inlinable`, so every client calls the *unspecialized generic* copy (309
    instructions, through witness tables).
  - It sits behind `String(parsingUTF8:count:)`, `String(parsingUTF16:codeUnitCount:)`, `Array(parsing:byteCount:)`,
    `Data(parsing:byteCount:)`, `InlineArray(parsing:)`, and `sliceSpan(objectStride:objectCount:)`.
  - The examples call it at 3 sites.

**Bytes:**

- Every read and every sub-cursor (`readSection(byteCount:)`, `read(byteCount:)`) is `@inlinable`, with its throw
  path a shared `throw .insufficientData` (see [2](#2-every-throw-site-is-its-own-path)).
- A sub-cursor of constant length folds the checks of the fields read from it. Reading the zip header as a 46-byte
  section is one bounds check, not seventeen.

**Patch:**

- `Status`'s three statics become `@inlinable` (with `RawValue` and `rawValue` `@usableFromInline`), and so do
  `ParsingError`'s two internal initializers.
- `_divide` becomes `@inlinable @inline(__always)`. `sliceSpan(byteCount:)` calls it, and both end in a new
  `_divideUnchecked(atOffset:)` without the redundant preconditions.

| Row | main | patched |
|---|---|---|
| Zip directory, sub-cursors | 317 K, 12 µs | **147 K, 6.9 µs** (Bytes 143 K, 6.9 µs) |
| Zip directory, field by field | 419 K, 17 µs | 275 K, 9.5 µs (Bytes 263 K, 8.8 µs) |
| Zip directory, checked once | 299 K, 15 µs | 155 K, 6.3 µs (Bytes 143 K, 6.6 µs) |
| MQTT PUBLISH stream | 4,076 K, 246 µs | 3,193 K, 175 µs (Bytes 2,900 K, 153 µs) |

In the first version of this comparison the patched sub-cursor parser ran fewer instructions than Bytes' own (147 K
against 199 K). The cause was in Bytes: its sub-cursors were made with `RawSpan.extracting(unchecked:)`, which lost the
section's constant length, so each field's check stayed. Building the sub-span from the base pointer fixed it (see
[What Bytes changed](#what-bytes-changed-after-the-first-comparison)). The same applies to any library: a sub-span
whose length the optimizer can't see as the constant it was made with keeps every check inside it.

### 2. Every throw site is its own path

`ParsingError` carries the byte offset where parsing failed: `status`, `_location`, and `userError: (any Error)?`.

- **Per-site code:** every throw site builds a different value, and on top of that runs the availability check, the
  witness-table accessor, and `swift_willThrowTypedImpl`. So every failing read has its own block.
- **The examples' total:**
  - 116 witness-table accessor calls, 98 `swift_allocError`, 37 availability checks, and 36 `swift_willThrowTypedImpl`;
  - 24 calls to the `invalidValue` getter and 16 to the `insufficientData` getter.
- **Effect on the zip parser:**
  - The `ParserSpan` function is 474 instructions against Bytes' 216.
  - Register pressure spills the cursor's position to the stack inside the loop (`stur`/`ldur`).

**Bytes:**

- `BytesError` is a one-byte enum, so every `throw .insufficientData` in a function is the same value, and LLVM merges
  them into one block.
- The location isn't lost: a throwing read consumes nothing, so after `catch`, `reader.byteOffset` is where the failed
  read started. Callers that want an offset read it there, at no cost to the success path.

**Patch:** only the inlinable `Status` constants. Merging throw sites would need either a location-free status or the
location recovered from the cursor, as Bytes does. That's an API decision, so it isn't in the patch.

The measured cost of the current design is the gap the patch leaves in the field-by-field rows (zip 275 K against
Bytes' 263 K, and the function is still 1.6× Bytes' size). Two alternatives were measured in earlier work
(`RESULTS.md`, 2026-11-09):

- Wrapping each read to attach a location cost 15% when the closure wasn't inlined.
- `catch { throw reader.located(error) }` cost 1.3%.

### 3. Run-time byte order is two inlined copies of every read

ELF and PCAPNG choose their byte order from the file, and the examples pass it to every read:

```swift
// ExampleELF (swift-binary-parsing's example)
nameOffset = try UInt32(parsing: &input, endianness: endian)
type = try HeaderType(parsing: &input, endianness: endian)
flags = try Flags(parsing: &input, endianness: endian)
virtualAddress = try UInt64(parsing: &input, endianness: endian)
// … ten fields per section header, each its own bounds check and its own throw path
```

- **`main`'s implementation:**

  ```swift
  self = try endianness.isBigEndian ? Self(_parsingBigEndian: &input) : Self(_parsingLittleEndian: &input)
  ```

  That is two complete reads, each with its own check and throw path, behind a branch.
- **Result:** it doesn't inline either. The examples call `specialized MultiByteInteger.init(parsing:endianness:)` out
  of line at 35 sites, and `init(parsing:storedAs:endianness:)` at 15.

**Bytes** makes the byte order part of the cursor's type, and the header a record:

```swift
// Bytes port: decide once, then a parser generic over the cursor's byte order (compiled for each)
return switch identification.byteOrder {
case .little: try parse(data, identification, LittleEndianBytes.self)
case .big: try parse(data, identification, BigEndianBytes.self)
}

@BinaryRecord   // no byte order given: reads in the cursor's
struct ELFSectionHeader64 {
    @Field(Byte4.self) var nameOffset: UInt32
    @Field(Byte4.self) var type: ExampleELF.SectionHeader.HeaderType
    @Field(Byte8.self) var flags: ExampleELF.SectionHeader.Flags
    // … 64 bytes, one bounds check
}
for _ in 0..<end.sectionHeaderCount {
    try sectionHeaders.append(reader.read(ELFSectionHeader64.self).sectionHeader)
}
```

**Patch:** one check and one load, then a select between the two byte swaps:

```swift
@inlinable @inline(__always)
public init(parsing input: inout ParserSpan, endianness: Endianness) throws(ParsingError) {
    try input._checkCount(minimum: MemoryLayout<Self>.size)
    let raw = unsafe input.consumeUnchecked(type: Self.self)
    self = endianness.isBigEndian ? raw.bigEndian : raw.littleEndian
}
```

`init(parsing:storedAs:endianness:)` now goes through it.

| Example | main | patched | Bytes |
|---|---|---|---|
| ELF `swift-help` | 29 K, 2.0 µs | 20 K, 1.4 µs | 9.0 K, 0.92 µs |
| ELF `helloworld` | 8,600 | 7,714 | 4,877 |
| PCAPNG, 1,000 packets | 4,870 K, 238 µs | 4,563 K, 219 µs | 4,090 K, 195 µs |

What remains (2.2× for ELF `swift-help`) is per-field checks where Bytes has one per header. The examples' header
initializers (`ProgramHeader.init(parsing:class:endian:)`, 233 instructions; `SectionHeader…`, 277) are separate
calls, and each field is still checked. An API that takes the byte order as a type would let a whole header compile to
one check:

- for example, a `ParserSpan` view such as `input.bigEndian { … }`;
- or a protocol-typed endianness: `UInt32(parsing: &input, BigEndian.self)`.

So would exposing the parser macro (see [7](#7-the-parser-macro-exists-but-isnt-public)).

### 4. Odd widths fold a slice byte by byte

`UInt32(parsing: &input, endianness: .big, byteCount: 3)` slices 3 bytes, then folds them:

```swift
let buffer = input.divide(atOffset: byteCount)
let loadedResult = unsafe buffer.withUnsafeBytes { bytes in
    unsafe bytes.reduce(0) { result, byte in result << 8 | Self(byte) }
}
```

That's 17 scalar instructions per value. The binary-plist example reads every variable-width integer and count this
way (`UInt(parsingBigEndian:byteCount:)`, `Int64(parsingBigEndian:byteCount:)`).

**Bytes:**

- `Byte3` is a type: `read(Byte3.self, .bigEndian)` is two overlapping 2-byte loads and a combine, 5.4 instructions per
  value, and the summing loop vectorizes (`Tools/loops`: `vector128`).
- `forEach(Byte3.self, .bigEndian)` turns into NEON `ld3`: 2.9 instructions per value.
- Run-time widths (`read(UInt64.self, byteCount:)`, `read(Int64.self, signedByteCount:)`) are one 8-byte load and a
  shift.

```swift
// Bytes
while reader.remainingByteCount >= 3 { sum &+= UInt64(try reader.read(Byte3.self, .bigEndian)) }
reader.forEach(Byte3.self, .bigEndian) { sum &+= UInt64($0) }
// ParserSpan
while input.count >= 3 { sum &+= UInt64(try UInt32(parsing: &input, endianness: .big, byteCount: 3)) }
```

**Patch:** `_consumeUnsignedBytes(_:bigEndian:)`:

- one 8-byte load from the value's start when the underlying memory has 8 bytes there, or one ending at the value's end;
- then a shift or a mask;
- a byte loop only when the whole buffer is under 8 bytes.

The signed form sign-extends with one shift pair.

| Row | main | patched | Bytes |
|---|---|---|---|
| 24-bit, per value | 4,458 K, 172 µs | 2,885 K, 95 µs | 1,427 K, 56 µs |
| BPList, 1,000 records | 30 M, 1,611 µs | 27 M, 1,433 µs | 22 M, 1,199 µs |

The patched loop is still scalar (24 instructions), because it chooses between the two load positions at run time.
Bytes' constant-width form has no branch:

- When `byteCount` is a literal (3 here), the two overlapping loads *inside* the value (2 + 2 bytes for 3; 4 + 4 for
  5–7) need no bounds beyond the value.
- After inlining they fold to Bytes' code.

That would be the next step.

### 5. `Array(parsing:count:)` reloads the array's count every element

`main`'s typed-throws `Array(parsing:count:parser:)` with `UInt32(parsingBigEndian:)` takes 359 µs for 196,608
values: 7.3 cycles per value for 14 instructions. The loop stores the new count and then loads it straight back:

```asm
L0: ldr  w27, [x23, x19]          ; the input word
    ldp  x26, x8, [x0, #0x10]     ; count and capacity, reloaded from the array header…
    add  x25, x26, #0x1
    cmp  x26, x8, lsr #1
    b.hs grow
L1: rev  w8, w27
    str  x25, [x0, #0x10]         ; …just after this iteration stored the count there
    add  x9, x0, x26, lsl #2
    str  w8, [x9, #0x20]
```

Each iteration waits on the previous one's store to reach the load (store-to-load forwarding): the loop runs at that
round trip, 7.3 cycles per value. A probe of
hand-written variants, each building the same array in its own function, pinned down the cause:

| Form, same values | Time |
|---|---:|
| `Array(parsing:count:)` (main) | 345 µs |
| hand-written `for _ in 0..<count { try values.append(UInt32(parsingBigEndian: &input)) }` | 343 µs |
| hand-written `while input.count >= 4 { try values.append(…) }` | 76 µs |
| counted loop, `_checkCount` once, `_unchecked` reads | 73 µs |
| `Array(unsafeUninitializedCapacity:)`, throwing reads | **12.8 µs** |

It isn't the library's `self = []; self.append` in an initializer: a local array gives the same 345 µs. It's a counted
append loop with a throwing read inside. Bytes' `forEach` loop keeps the count in a register (75 µs), but it appends too.

**Patch:**

- The typed-throws form writes into `Array(unsafeUninitializedCapacity: count)` when `count <= input.count`, and falls
  back to appending otherwise (see [hostile counts](#a-hostile-count-crashes-arrayparsingcount)).
- The untyped-closure form keeps appending. Writing in place cost the ELF example's small header tables 5–22% there,
  because that closure isn't inlined and the in-place path adds a second loop and an allocation call.

| Row | main | patched | Bytes |
|---|---|---|---|
| `UInt32` into an array | 2,757 K, 348 µs | **140 K, 14 µs** | 2,363 K, 75 µs (`forEach` and append); **127 K, 14 µs** (`read(_:_:count:)`) |

In the first version of this comparison this was the one place where the patched library was far ahead of Bytes.
Bytes copied it, without `unsafe` in the library:

- `read(Byte4.self, .bigEndian, count: n)` checks `n` against the bytes left, then fills the array with
  `append(addingCapacity:)`, whose `OutputSpan` the existing bulk read `read(_:_:into:)` writes: 127 K, 14 µs.
  `append(addingCapacity:)` reserves exactly, so a separate `reserveCapacity` first only added work (20% for 8 values).
- `readArray(count:minimumElementByteCount:_:)` does the same for any element, read by a closure. It checks `count`
  against `remainingByteCount / minimumElementByteCount` before reserving anything (the hostile-count rule below).
  From 256 elements it writes in place; below that it reserves and appends. In place for every count cost the ELF
  port's 9 and 56 headers 20% in time, as it did the patch's untyped form: `Array(capacity:)` and
  `append(addingCapacity:)` aren't inlined, so their closure, and the element closure inside it, are indirect calls.

The same lesson for `Array(parsing:count:)`: write in place where the per-element closure is inlined, and append
(with the count checked first) for short tables.

### 6. The NUL scan is a byte loop

`String(parsingNulTerminated:)` finds the terminator with `buffer.firstIndex(of: 0)`: a generic `Collection` loop, a
byte per iteration.

**Bytes:** `read(utf8TerminatedBy: 0)` scans 16 bytes at a time.

**Patch:** `_firstZeroByteOffset()`:

- 8 bytes per step with the has-zero-byte test, `(w − 0x01…01) & ~w & 0x80…80`, whose lowest flagged byte is the first
  zero;
- then a byte loop for the last up to 7 bytes.

| Row | main | patched | Bytes |
|---|---|---|---|
| ELF `swift-help`, 56 section names | 37 K, 2.5 µs | 32 K, 2.1 µs | 23 K, 1.7 µs |

Most of what remains is the example's own per-call work: a `Data.withParserSpan` per name, and two seeks. The names are short (5–25
bytes), so the scan is a small part of the row.

### 7. The parser macro exists but isn't public

`BinaryParsingMacros` contains a `ParserMacro` that rewrites a parser into one `_checkCount(minimum:)` and `_unchecked:`
reads. It is the same thing `@BinaryRecord` does for Bytes, but `BinaryParsing` doesn't declare it, so users must write
the unsafe form by hand:

```swift
// ParserSpan, by hand (the "checked once" row)
try input._checkCount(minimum: 46)
guard unsafe UInt32(_unchecked: (), parsingLittleEndian: &input) == 0x0201_4B50 else { throw BadSignature() }
unsafe fields.add(UInt16(_unchecked: (), parsingLittleEndian: &input))
// … every field `unsafe`, and correct only while the 46 is right

// Bytes
@BinaryRecord(.littleEndian)
struct CentralDirectoryHeader {
    @Field(Byte4.self, expecting: 0x0201_4B50) var signature: UInt32
    @Field(Byte2.self) var versionMadeBy: UInt16
    // …
}
let header = try reader.read(CentralDirectoryHeader.self)   // one check, no `unsafe` in user code
```

- **On `main`, hand-written isn't enough.** The checked-once `ParserSpan` parser runs 299 K instructions, barely fewer
  than the sub-cursor version's 317 K, because the slices around the header are still calls (see
  [1](#1-slicespanbytecount-and-its-relatives-arent-inlined)).
- **With the patch,** it ties Bytes' macro records: 155 K, 6.3 µs, against Bytes' 143 K, 6.6 µs. (In the first version
  it was the fastest row, against Bytes' 199 K, before Bytes' sub-span fix.)

A public, safe macro (or a record type) would give every user that result without `unsafe`.

## Where the examples lose time outside the library

- **QOI (4.7× and 61× slower than the port):**
  - The example appends each pixel to a `Data` (`append(_:count:)` through `withUnsafeBytes`) and keeps the 64-entry
    cache in an `Array`.
  - The port writes into preallocated memory with `BytesWriter` and keeps the cache in an `InlineArray`. It also fills
    each run at once: one 16-byte-pattern fill instead of a pixel per iteration, `write(repeating:byteCount:count:)`.
  - The example's `TODO: Use OutputRawSpan instead of Data` is the fix. The "same algorithm" rows show the library
    itself costs nothing here.
- **LZ4 (50–69×, 706 K mallocs for 10.6 MB):**
  - The example builds each block in a `Data` and copies every match through a new `Array`
    (`let slice = Array(blockData[range])`).
  - The port writes each block straight into the output's capacity. It copies literals 16 bytes at a time
    (`write(from:byteCount:allowingOverrun:)`) and copies matches with `copy(fromDistance:count:allowingOverrun:)`
    (16-byte steps, and short distances as repeating patterns).
  - The example's `TODO: Switch to OutputSpan when we can implement a copying append` is the fix: `OutputSpan` and
    `OutputRawSpan` are in the standard library now.
- **PNG:** the example tracks chunk order in a `Set`, three allocations per file. The port uses a bit mask: 12 → 9
  mallocs on `tiny.png`, 13 → 10 on `tricolor.png`.

Since the examples are how people learn the library, an output side (even a small `OutputRawSpan` helper for "append
this span", "repeat this pattern", and "copy from distance") would change how fast code written with swift-binary-parsing
is in practice more than any change to `ParserSpan`.

## Robustness findings

Found while porting. Each was reproduced, and the ports reproduce the examples' behavior so the outputs match.

### A hostile count crashes `Array(parsing:count:)`

`Array(parsing:count:parser:)` calls `reserveCapacity(count)` before reading anything. A 14-byte input claiming 2^53
`UInt32`s kills the process instead of throwing:

```
claimed count 9007199254740992
Fatal error: failed to allocate 36028797018964000 bytes of memory with alignment 8
```

A claim of 2^40 "succeeds": it reserves 4 TB of virtual memory, then throws `insufficientData`. The patch caps the
reservation at `input.count`, and writes in place only when `count <= input.count`.

The same applies wherever a count from the input sizes an allocation before the data is checked.

### Other findings

- **The error location is 0.** `Int(parsing:storedAsLittleEndian:)` and its relatives throw `.invalidValue` with
  `location: 0` (`FixedWidthInteger.init(_throwing:)`), not the value's position.
- **The BPList example:**
  - It sign-extends 1-, 2-, and 4-byte integers (`sample.plist`'s `score_m = 240` parses as −16); the format's are
    unsigned.
  - It reads dates as a `Double`'s bits in an `Int64`, and returns UIDs as data.
  - It decodes UTF-16 strings in the machine's byte order; the format stores them big-endian.
- **The PCAPNG example:**
  - It reads the 6-byte MAC-address option as 8 bytes, so a well-formed one throws.
  - It traps on an interface block shorter than 20 bytes.

## Where swift-binary-parsing is as fast or faster

- **Standard-width integers:** identical. One check and one load per value; both loops vectorize (198 K instructions,
  10 µs, either library).
- **The decoders' "same algorithm" ports:**
  - QOI ties: within 1% in instructions, and within 4% in time (`ParserSpan` ahead on `antelope.qoi`).
  - LZ4: Bytes is 7–14% faster in time; `ParserSpan` runs 22–25% more instructions.
  - The work is the decoding, not the reads.
- **Patched, on the fixed-size zip records:** a tie (0.96–1.00× in time); Bytes runs 3–8% fewer instructions. In the
  first version the patch was 8–15% faster than Bytes here.
- **Patched, on arrays of integers:** a tie with Bytes' `read(_:_:count:)` (14 µs each; Bytes 127 K instructions,
  `ParserSpan` 140 K). In the first version Bytes had only `forEach` and append, 5× slower.
- **What Bytes took from swift-binary-parsing earlier** (`RESULTS.md`):
  - `atomically { }`;
  - throwing instead of trapping when an untrusted value doesn't fit an `Int`;
  - sign extension for odd widths.

## Recommendations, in order

Measured gains are from the patch, on `main`, with every change applied together (one run). Each is credited to the rows
that run its code; where two changes share rows, both are named. The first seven are local changes with no API impact.

| # | Change | Effort | Measured |
|---|---|---|---|
| 1 | `_divide(atByteOffset:)` `@inlinable` (it's `@usableFromInline` only: clients call the unspecialized generic). `sliceSpan(byteCount:)` and `_divide` `@inline(__always)`, ending in a divide without the preconditions the guards prove | a few lines | zip −34 to −54% instructions, −43 to −58% time; MQTT −22% instructions, −31% time (with 2) |
| 2 | `ParsingError.Status`'s statics and `ParsingError`'s internal initializers `@inlinable` | a few lines | part of 1: no out-of-line getter per throw site; smaller callers inline |
| 3 | `Array(parsing:count:)` (typed): write into `Array(unsafeUninitializedCapacity:)` when `count <= input.count`; cap every reservation at `input.count` | 20 lines | 25× faster for integers; fixes the hostile-count crash |
| 4 | `init(parsing:endianness:)` and `init(parsing:storedAs:endianness:)`: one check, one load, a select | 10 lines | ELF `swift-help` −31%, `helloworld` −11%, PCAPNG −6.5% instructions (with 1) |
| 5 | Odd widths (`byteCount:` below the type's size) from one load and a shift | 40 lines | 24-bit −35% instructions, −40% time; BPList −8 to −10% (with 1) |
| 6 | `String(parsingNulTerminated:)`: a word-at-a-time scan | 20 lines | ELF section names −13.5% |
| 7 | `seek(toRelativeOffset:)`: `&+=` after the range check (the last trapping add #74 left) | 1 line | in 1's numbers |
| 8 | Odd widths of a literal width from overlapping loads inside the value (no run-time branch, vectorizable) | API-neutral | the remaining 2× on 24-bit (Bytes' `Byte3` form) |
| 9 | Make the parser macro public, or add a record type: one check per fixed-size structure without user `unsafe` | API | the "checked once" row: 155 K vs 275 K for field by field |
| 10 | A byte order as a type (or a big-/little-endian view of `ParserSpan`), so a header reads with one check and no per-field select | API | the remaining 1.5–2× in ELF and PCAPNG |
| 11 | A throw-site design that merges: a location recovered from the cursor (a throwing parse consumes nothing), or a smaller error | API | code size and register pressure in every parser; earlier measurements put a located wrapper at 1.3–15% |
| 12 | The examples: `OutputRawSpan`/`OutputSpan` for output, `InlineArray` for small tables, no `Set` for a handful of flags | examples | QOI 4.7–61×, LZ4 50–69× |

## What Bytes changed after the first comparison

The first version of this document found two rows where the patched library passed Bytes, and both causes were in
Bytes. This round fixed them, then an adversarial review of Bytes' primitives and macros found robustness bugs, also
fixed. Bytes' rows, `bpc-1206-main` (before) → `bpc-1206-final` (after), same machine:

| Row | Before | After | Change |
|---|---|---|---:|
| Zip directory, sub-cursors | 199 K, 7.4 µs | 143 K, 6.4 µs | −28% instructions |
| Zip directory, macro records | 200 K, 7.4 µs | 143 K, 6.9 µs | −28% |
| Zip directory, field by field | 285 K, 9.9 µs | 263 K, 8.6 µs | −7.7% |
| `UInt32` into an array | 2,365 K, 76 µs (`forEach`, append) | 127 K, 14 µs (`read(_:_:count:)`) | **5.4× faster** |
| MQTT PUBLISH stream | 2,978 K, 165 µs | 2,900 K, 151 µs | −2.6% |
| BPList `sample.plist` | 95 K, 5.2 µs, 35 mallocs | 80 K, 4.5 µs, 25 mallocs | −16% |
| BPList, 1,000 records | 25 M, 1,347 µs, 8,985 mallocs | 22 M, 1,199 µs, 6,963 mallocs | −11% |
| LZ4, exact literal copies (`read(byteCount:)` per literal), `swift-help` / `tricolor` | 49 M / 162 K | 45 M / 147 K | −8 to −9% |
| LZ4, overrun literal copies, `swift-help` / `tricolor` | 46.0 M / 153 K | 46.7 M / 155 K | +1.5% (time −3%; not traced) |
| ELF `swift-help` / `helloworld` | 9,463 / 4,983 | 9,013 / 4,877 | −4.8% / −2.1% |

**Sub-spans from the base pointer.** `RawSpan.extracting(unchecked:)` computes the new count as `upper − lower` with an
overflow check, behind the range's own `lower <= upper` precondition. After it, LLVM no longer knew a 46-byte section
was 46 bytes, and every field read from it kept its check. Bytes' sections, `read(byteCount:)`, and the record reads now
build the sub-span from the base pointer and the offset the caller has already checked, with the parent's lifetime
(`_overrideLifetime(_:copying:)`). Prefixed-section rows in Bytes' own benchmarks dropped 24–25%, fixed-size records
28%.

**Bulk reads into arrays.** `read(_:_:count:)` and `readArray(count:minimumElementByteCount:_:)` (see
[5](#5-arrayparsingcount-reloads-the-arrays-count-every-element)). The ELF port tried `readArray` and went back to a
`reserveCapacity` and `append` loop: below 256 elements `readArray` appends too, but its element closure is called
from both of its paths and isn't inlined, which cost 56 headers 12% (10,131 against 9,013 instructions). The BPList
port keeps it: its elements are whole object reads, and its offset table runs to 8,990 entries.

**From the adversarial review** (a separate reviewer given the code, not the conclusions; each fix has a test):

- `nextSpan(maxCount:)` with a negative `maxCount` moved the cursor backwards, before the span, and the unchecked
  loads after it read there. Now clamped at 0, once per chunk. (Clamping in the inner loop instead cost `for`-`in` over
  3-, 5-, 6-, and 7-byte values 9% more instructions.)
- A `@BinaryRecord`'s `write(to:)` left a partial record behind when a later field threw: it now checks capacity once
  and rewinds on any throw. A `@BitFields` type's `init(parsing:)` consumed its bytes when its own validation threw:
  it now rewinds. Bytes' contract is that a throwing read or write consumes nothing (the same contract
  [2](#2-every-throw-site-is-its-own-path) relies on to recover a location).
- A `@BitFields` integer field wider than its type (say, 9 bits in a `UInt8`) truncated silently. It is now a compile-time
  error naming the field and the width.
- The `BitField<Int>` setter's range check was an `assert`, so release builds wrote out-of-range values into the
  neighboring fields; it is a `precondition` now.

Rejected: removing the branch on a nil base address per sub-span (one well-predicted branch); preconditions on
byte alignment (a documented contract, already checked); a separate fixed-size overload of `readArray` (the
`minimumElementByteCount` check covers its purpose).

## Reproducing

```sh
Tools/test-data fetch swift-binary-parsing swift-help-lz4    # the examples' sample files and swift-help.lz4
cd BinaryParsingComparison
swift test                                                   # every pair gives the same output
swift package --disable-sandbox benchmark baseline update NAME --no-progress
BINARY_PARSING=0.0.4 swift package --disable-sandbox benchmark baseline update NAME-004 --no-progress
# the patch: a checkout named swift-binary-parsing at b98530d with Patches/swift-binary-parsing-tuned.patch applied
BINARY_PARSING=/absolute/path/swift-binary-parsing swift package --disable-sandbox benchmark baseline update NAME-patched --no-progress
../Tools/bench-table . --metric 'Instructions|wall|Malloc' NAME-004 NAME NAME-patched
```

Baselines, in `.benchmarkBaselines/ComparisonBenchmarks/`: `bpc-1206-final` and `bpc-1206-final-tuned` (this version;
`bpc-1206-final-elf` for the ELF port's rows), and `bpc-1206-v004`, `bpc-1206-main`, and `bpc-1206-tuned3` (the
first version, Bytes before its changes).
The history behind this document, with earlier analyses and runs on an M1 Max, is in `RESULTS.md`.
