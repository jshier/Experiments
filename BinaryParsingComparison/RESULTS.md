# Bytes vs swift-binary-parsing

`Bytes` (../Bytes) against Apple's [swift-binary-parsing](https://github.com/apple/swift-binary-parsing)
(`BinaryParsing`, `ParserSpan`) at `main` (`b98530d`, 2026-11-19; the 0.0.4 tag with `BINARY_PARSING=0.0.4`) on
the same work. Two directions:

- Our parsers ported to `ParserSpan`: the zip central directory, integer runs, and an MQTT PUBLISH stream.
- All six of its example parsers ported to `Bytes`: QOI, LZ4, ELF, PNG, PCAPNG, and BPList.

The example parsers are also measured as published (`Sources/Workloads/Example*.swift`, copied with only
their types renamed). Every variant of a workload produces identical output (`swift test`): the LZ4
decoders reproduce the original files, and the QOI decoders match the example's pixels.

Medians from `swift package --disable-sandbox benchmark`, M3 Ultra, macOS 27.2.1, Swift 6.4.4 (2026-12-06; earlier sections
name their own versions). The 2026-11-19 section repeats every benchmark on an M1 Max; the others are M3 Ultra.
`COMPARISON.md` is the write-up for swift-binary-parsing's authors: results, causes in the machine code, and a patch.

## 2026-12-06, later: Bytes after the comparison's fixes (baselines `bpc-1206-final`, `bpc-1206-final-tuned`, `bpc-1206-final-elf`)

Bytes took the two causes the first comparison found on its side, then fixes from an adversarial review of its
primitives and macros (`COMPARISON.md`, "What Bytes changed after the first comparison"; `Bytes/Benchmarks/RESULTS.md`,
same date). Same machine and compilers. New benchmark: "UInt32 big-endian, into an array: Bytes
(read(_:_:count:))".

**Bytes' rows, `bpc-1206-main` → `bpc-1206-final`** (instructions, time):

| Row | Before | After |
|---|---|---|
| Zip, sub-cursors | 199 K, 7.4 µs | 143 K, 6.4 µs (−28%) |
| Zip, macro records | 200 K, 7.4 µs | 143 K, 6.9 µs (−28%) |
| Zip, field by field | 285 K, 9.9 µs | 263 K, 8.6 µs (−7.7%) |
| `UInt32` into an array | 2,365 K, 76 µs (`forEach`) | 127 K, 14 µs (`read(_:_:count:)`) |
| MQTT PUBLISH stream | 2,978 K, 165 µs | 2,900 K, 151 µs |
| BPList sample / 1,000 records | 95 K / 25 M | 80 K / 22 M (−16% / −11%; 22–29% fewer mallocs) |
| LZ4 exact literal copies | 49 M / 162 K | 45 M / 147 K (−8 to −9%) |
| LZ4 overrun literal copies | 46.0 M / 153 K | 46.7 M / 155 K (+1.5%, time −3%; not traced) |
| ELF `swift-help` / `helloworld` (`bpc-1206-final-elf`) | 9,463 / 4,983 | 9,013 / 4,877 |

**Against `ParserSpan`** (`bpc-1206-final`; × = `ParserSpan` over Bytes, time):

| Row | `main` | patched |
|---|---:|---:|
| Zip, field by field | 1.97 | 1.08 |
| Zip, sub-cursors | 1.87 | 1.00 |
| Zip, checked once | 2.18 | 0.96 |
| `UInt32` into an array | 25 | 1.00 |
| 24-bit per value | 3.07 | 1.73 |
| MQTT | 1.63 | 1.14 |
| LZ4 same algorithm | 1.07–1.14 | 1.07–1.17 |
| QOI same algorithm | 0.96–1.01 | 0.95–1.00 |
| Examples as published (ELF, PNG, PCAPNG, BPList) | 1.05–2.23 | 0.89–1.55 |

The patched library no longer passes Bytes anywhere beyond noise (it had in the zip records, by 8–15%, and arrays, 5×).

**Port changes:** `Integers.array32Bytes` (`read(Byte4.self, .bigEndian, count:)`); BPList's offset table, arrays,
and UTF-16 strings through `readArray` and `read(_:_:count:)`. ELF tried `readArray` (`bpc-1206-final`: 10,131
instructions for `swift-help`) and went back to `reserveCapacity` and `append` (9,013): `readArray`'s element closure,
called from two paths, isn't inlined, and in place for all counts was 20% slower in time on its 56 headers.

## 2026-12-06: Bytes at 3426f29 against `main`, 0.0.4, and a patched `main` (baselines `bpc-1206-v004`, `bpc-1206-main`, `bpc-1206-tuned3`)

Every benchmark against three versions of swift-binary-parsing, on the M3 Ultra (macOS 27.2.1, Swift 6.4.4, Xcode
27.3), Bytes at `3426f29`. `Package.swift` now pins `main` at `b98530d` by default; `BINARY_PARSING=0.0.4` selects the
tag and `BINARY_PARSING=/abs/path` a local checkout. The full tables, the causes from the machine code, and twelve
recommendations are in `COMPARISON.md` (also published as a doc); this section keeps the summary.

**New benchmarks:**

- "Zip directory, checked once: ParserSpan (_unchecked)": `_checkCount(minimum: 46)` and `_unchecked:` reads, what
  swift-binary-parsing's unexposed `ParserMacro` generates, against Bytes' `@BinaryRecord`.
- "UInt32 big-endian, into an array": Bytes `forEach` and append against `Array(parsing:count:)`.

**Bytes against `main`** (`bpc-1206-main`, time and instructions, "×" = `ParserSpan` over Bytes):

| Row | Bytes | `ParserSpan` | × time |
|---|---|---|---:|
| Zip, field by field | 9.9 µs, 285 K | 17 µs, 420 K | 1.72 |
| Zip, sub-cursors | 7.4 µs, 199 K | 13 µs, 318 K | 1.75 |
| Zip, checked once | 7.4 µs, 200 K | 15 µs, 300 K | 2.02 |
| `UInt32` into an array | 76 µs, 2,365 K | 359 µs, 2,759 K | 4.72 |
| 24-bit per value | 56 µs, 1,427 K | 159 µs, 4,461 K | 2.84 |
| MQTT PUBLISH stream | 165 µs, 2,978 K | 253 µs, 4,078 K | 1.53 |

The same-algorithm LZ4 and QOI rows tie (0.94–1.01× time). The examples as published are 1.2–2.2× slower than their
Bytes ports (ELF `swift-help` 2.21×), QOI 4.7–61× and LZ4 50–69× (their output side).

**0.0.4 → `main`** (#74, `&+=` in `consumeUnchecked`): zip field by field −9.1% instructions, −26% time; QOI −5.8%;
MQTT −2.9%; LZ4 +1.9%/+2.8% (not traced); the rest within ±1%.

**The patched `main`** (`Patches/swift-binary-parsing-tuned.patch`, 161 lines added, 34 removed; its 65 tests pass;
the fork is in `~/Scratch/binary-parsing-comparison.noindex/tuned`): `_divide` and `sliceSpan` inlined without the
redundant preconditions, `ParsingError`'s statics `@inlinable`, a one-load run-time-endianness read, odd widths from
one 8-byte load, a word-at-a-time NUL scan, and `Array(parsing:count:)` written in place with the reservation capped.
Against Bytes in the same run: zip 0.85–0.97× time (faster than Bytes), `UInt32` into an array 0.19× (14 µs), 24-bit
1.75×, MQTT 1.10×, ELF `swift-help` 1.5×.

- The in-place untyped-closure `Array(parsing:count:)` (run `bpc-1206-tuned2`, not kept) cost ELF `helloworld` 7,699
  → 9,423 instructions: the untyped closure isn't inlined, and the in-place path adds a loop and an allocation call.
  Only the typed-throws form writes in place.
- `Array(parsing:count:)` on `main` crashes on a hostile count: a 14-byte input claiming 2^53 `UInt32`s dies in
  `reserveCapacity` ("failed to allocate 36028797018964000 bytes").

**For Bytes:** the patched `Array(parsing:count:)` is 5× faster than `forEach` and append. Bytes has no in-place bulk
read into an array, and should get one (`LESSONS.md`, 2026-12-06).

## 2026-11-19: M1 Max against M3 Ultra (baselines `trk-final` → `m1max`)

A new machine, an Apple M1 Max (8 P + 2 E cores, P cores about 3.23 GHz, 12 MB P-cluster L2, 64 GB LPDDR5, 400
GB/s), against the M3 Ultra of the sections below (24 P + 8 E, about 4.05 GHz, 819 GB/s): clock ratio 1.25. Same compiler (Swift
6.4.4, Xcode 27.3), macOS 27.2.1 on the M1 Max. The M1 Max lacks I8MM, BF16, and SME (the M3 has no SME either). Full run of the
49 timed benchmarks (all single-threaded) with `baseline update m1max`, nothing else benchmarking. The M3 side is
`trk-final` (2026-11-17), which predates the 2026-11-18 ELF work (below), so the M3 baseline and this checkout are
not quite the same code (see "Same code?"). Times are p50 in µs, "speedup" is the other library's time over Bytes'
(above 1: Bytes is faster), and each cell is M3 / M1 Max.

**Headline.** M1 Max time over M3 Ultra time, geometric mean over 49 benchmarks: **1.30** (1.295; Bytes' 26 rows
1.28, the other library's 23 rows 1.31). Clock alone is 1.25, so about 4% per clock is the M3's. Mallocs are
identical in all 49.

**Same code?** Instructions agree within 2% in 45 of 49. Four differ more:

| Benchmark | M3 | M1 Max | Change | Reason |
|---|---|---|---|---|
| ELF swift-help, section names, Bytes | 25 K | 19 K | −24% | the 2026-11-18 NUL-terminated string read (below: 25 K → 19 K), after `trk-final` |
| ELF swift-help, Bytes | 9,097 | 8,703 | −4.3% | same change (below: 9,095 → 8,647) |
| ELF helloworld, Bytes | 3,869 | 4,103 | +6.0% | below: 4,053 → 3,977 after the change, so +3.2% unexplained; the example moved +2.0% too (7,667 → 7,819). Not investigated |
| PNG tiny.png, Bytes | 18 K | 17 K | −5.6% | printed in K: one K is the resolution |

Time ratios for those four aren't hardware alone. Everything else is the same instructions on both.

**Do the Bytes speedups hold?** Yes. Speedups over the same work, M3 / M1 Max (instructions, identical on both
unless noted, in the last column):

| Pair | Bytes µs | Other µs | Speedup | Instr. ratio |
|---|---|---|---|---|
| ELF helloworld vs example | 0.75 / 0.79 | 0.96 / 1.08 | 1.28 / 1.37 | 1.98 / 1.91 |
| ELF swift-help vs example | 1.0 / 1.0 | 2.09 / 2.50 | 2.08 / 2.50 | 3.08 / 3.22 |
| ELF swift-help, section names vs example | 1.71 / 1.71 | 2.38 / 3.13 | 1.39 / 1.83 | 1.40 / 1.84 |
| PNG tiny.png vs example | 1.50 / 1.71 | 1.96 / 2.29 | 1.31 / 1.34 | 1.44 / 1.53 |
| PNG tricolor.png vs example | 1.83 / 2.17 | 2.21 / 2.79 | 1.20 / 1.29 | 1.39 |
| PNG antelope.png vs example | 80 / 120 | 81 / 122 | 1.01 / 1.02 | 1.02 |
| PCAPNG sample.pcap vs example | 1.13 / 1.33 | 1.67 / 1.50 | 1.48 / 1.12 | 1.17 |
| PCAPNG 1,000 packets vs example | 194 / 274 | 235 / 326 | 1.21 / 1.19 | 1.19 |
| BPList sample.plist vs example | 5.17 / 6.58 | 6.34 / 8.75 | 1.23 / 1.33 | 1.20 / 1.22 |
| BPList 1,000 records vs example | 1,304 / 1,830 | 1,649 / 2,372 | 1.26 / 1.30 | 1.20 |
| QOI tricolor.qoi, run fills vs example | 74 / 87 | 4,387 / 5,661 | 59 / 65 | 79 |
| QOI antelope.qoi, run fills vs example | 7,160 / 9,708 | 35,000 / 45,000 | 4.89 / 4.64 | 6.88 |
| QOI tricolor.qoi, pixel runs vs ParserSpan | 174 / 243 | 176 / 243 | 1.01 / 1.00 | 1.00 |
| QOI antelope.qoi, pixel runs vs ParserSpan | 7,909 / 11,000 | 7,766 / 11,000 | 0.98 / 1.00 | 1.07 |
| LZ4 tricolor.qoi.lz4 vs example | 6.54 / 8.34 | 380 / 512 | 58 / 61 | 46 |
| LZ4 swift-help.lz4 vs example | 2,513 / 3,295 | 171,000 / 244,000 | 68 / 74 | 67 |
| LZ4 tricolor, exact literal copies vs ParserSpan | 6.80 / 9.17 | 7.33 / 11.0 | 1.08 / 1.20 | 1.10 / 1.11 |
| LZ4 swift-help, exact literal copies vs ParserSpan | 4,028 / 4,878 | 3,746 / 5,145 | **0.93 / 1.05** | 1.10 |
| MQTT PUBLISH stream vs ParserSpan | 170 / 232 | 244 / 310 | 1.44 / 1.34 | 1.29 |
| Zip directory, fields vs ParserSpan | 9.8 / 12 | 23 / 34 | 2.35 / 2.83 | 1.62 |
| Zip directory, fixed-size records vs ParserSpan | 7.3 / 11 | 15 / 19 | 2.06 / 1.73 | 1.63 |
| 24-bit big-endian, per value vs ParserSpan | 56 / 78 | 177 / 230 | 3.16 / 2.95 | 3.13 |
| 24-bit big-endian, `forEach` vs ParserSpan per value | 49 / 62 | 177 / 230 | 3.61 / 3.71 | 5.79 |
| UInt32 big-endian, per value vs ParserSpan | 9.92 / 13 | 9.92 / 13 | 1.00 / 1.00 | 1.00 |

Not in the table (no counterpart): Zip directory with macro records, Bytes 7.3 / 11 µs, 199 K instructions;
UInt32 `forEach`, 9.9 / 13 µs, 197 K.

- **Measured.** Bytes is faster than the other library, or tied, in every pair on both machines but one (below). The
  instruction ratios in the 2026-11-17 table are the same on the M1 Max (3.08 → 3.22 for ELF swift-help only because
  of the 2026-11-18 change). For the 18 pairs with Bytes' times at or above 5 µs on both machines and identical
  instructions (the rest are 1–2 µs medians, at the framework's resolution, or one of the four listed), the speedup
  changed by +2% on average (geometric mean; −16% to +21%). LZ4 and QOI against the example: 59–74x on both, 4.9x →
  4.6x for QOI antelope. The large movers are all small: Zip directory 2.35 → 2.83 (+21%) and fixed-size records 2.06 →
  1.73 (−16%) are 7–34 µs with a 1 µs resolution (e.g. 7.3 → 11 µs is a 50% step in the Bytes column), and the
  M1 Max's PCAPNG sample.pcap speedup, 1.48 → 1.12, is the example getting faster (1.67 → 1.50 µs) while Bytes slowed.
- **The one flip:** LZ4 `swift-help`, exact literal copies against the `ParserSpan` port of the same algorithm. On
  the M3 Ultra Bytes was 7.5% slower (4,028 against 3,746 µs) with 10% fewer instructions (49 M against 54 M); on
  the M1 Max it is 5.5% faster (4,878 against 5,145). Going to the M1 Max the `ParserSpan` decoder slowed 37% and
  Bytes' 21%: the M3 ran the `ParserSpan` loop at a relatively higher rate. Why wasn't investigated (instruction
  counts are identical on both machines, so it is a difference in how the two loops execute, not in the code). The
  tricolor.qoi.lz4 version of the same pair went 1.08 → 1.20. The two "same algorithm" QOI rows tie on both machines
  (1.01 and 0.98 on the M3, 1.00 and 1.00 on the M1 Max).
- **Slowdowns by row.** Most rows take 1.2–1.5x as long on the M1 Max. PNG antelope.png slowed most among the long
  rows, 1.50x for both parsers (80 → 120 µs, 81 → 122 µs; it copies 281 16 KB chunks, same instructions), more than
  the clock ratio. Whether it is memory-system bound (400 against 819 GB/s, 12 MB cluster L2) wasn't checked.
- **Throughput rows** (the framework's iterations per second) mostly move by −17 to −34% (large rates are printed
  rounded to thousands): the same information as the times (a 1.3x slowdown is −23%).
- The M1 Max baselines are `m1max`, in `.benchmarkBaselines/ComparisonBenchmarks/`; no parser changed for this.

## 2026-11-18: cursor-order records, NUL-terminated strings, padded records (baselines `d2-start` → `d2-api2`, Swift 6.4.4)

The ports use Bytes' new API: `@BinaryRecord` without a byte order (the cursor's: ELF's headers are one record type
read by either endianness's reader), `Byte`, `Padding` and `Reserved` fields, `read(utf8TerminatedBy: 0)` (ELF
section names, PNG text keywords: a 16-byte scan), `read(_:signedByteCount:)` (BPList's run-time integer widths), and
`forEachRecord(… paddedTo: 4)` (PCAPNG). `PortSupport.swift` is down to one helper. Instructions, p50:

| Workload | d2-start | d2-api2 | Change |
|---|---|---|---|
| ELF swift-help, section names | 25 K | 19 K | **−24%** |
| ELF swift-help | 9,095 | 8,647 | −4.9% |
| ELF helloworld | 4,053 | 3,977 | −1.9% |
| BPList sample.plist | 93 K | 92 K | −1.1% |
| LZ4, exact literal copies | 49 M | 49 M | 0 (+2% with the checked `read(byteCount:)`'s first form, two compares; one unsigned compare fixed it) |
| PNG, PCAPNG, QOI, zip directory, MQTT | | | unchanged |

The example parsers (unchanged) moved by 0–1.6%, the noise of a rebuilt binary.

## 2026-11-17: every example, MQTT both ways, macro records (baseline `trk-final`, Swift 6.4.4)

The four examples not yet ported (ELF, PNG, PCAPNG, BPList) now have `Bytes` versions
(`Sources/Workloads/ELF.swift`, …; the examples themselves as `Example*.swift`). Each port builds the example's own
result types, so both sides allocate the same arrays and strings and only the parsing differs; tests compare every
value (`ExamplePortTests`). Instructions, p50:

| Workload | Example (ParserSpan) | Bytes | Ratio | Mallocs (example / Bytes) |
|---|---|---|---|---|
| ELF helloworld | 7,667 | 3,869 | 1.98 | 2 / 2 |
| ELF swift-help | 28 K | 9,097 | **3.08** | 2 / 2 |
| ELF swift-help, 56 section names | 35 K | 25 K | 1.40 | 7 / 7 |
| PNG tiny.png | 26 K | 18 K | 1.44 | 12 / 9 |
| PNG tricolor.png | 32 K | 23 K | 1.39 | 13 / 10 |
| PNG antelope.png | 1,410 K | 1,389 K | 1.02 | 298 / 295 |
| PCAPNG sample.pcap | 14 K | 12 K | 1.17 | 8 / 8 |
| PCAPNG 1,000 packets (synthetic) | 4,846 K | 4,084 K | 1.19 | 2,786 / 2,786 |
| BPList sample.plist | 113 K | 94 K | 1.20 | 35 / 35 |
| BPList 1,000 records (synthetic) | 30 M | 25 M | 1.20 | 8,985 / 8,985 |
| MQTT PUBLISH, 10,000 packets (`ParserSpan` port / Bytes) | 4,198 K | 3,265 K | 1.29 | 0 / 0 |
| Zip directory, 2,000 entries: ParserSpan fields / records | 461 / 325 K | 285 / 199 K | 1.62 / 1.63 | 0 / 0 |
| Zip directory, `@BinaryRecord` (BytesMacros) | | 199 K | | 0 |

**What made the difference** (`Tools/calls`, function sizes):

- **Byte order at run time.** ELF and PCAPNG pass an `Endianness` to every read: each field is an out-of-line
  `MultiByteInteger.init(parsing:endianness:)` (52 instructions) with its own throw path. The ports choose the order
  once and call a parser generic over the cursor's order, compiled for each; a 64-bit ELF section header is one
  bounds check.
- **PNG:** the example tracks chunk order in a `Set` (3 allocations); on antelope.png both copy 281 16 KB chunks.
- **BPList:** every variable-width integer is a generic, out-of-line byte loop in the example; one 8-byte load and a
  shift in the port.
- **MQTT:** `sliceSpan`/`sliceUTF8Span` are out-of-line calls (5 sites) and variable-byte integers a loop of checked
  reads; Bytes reads `read(sectionPrefixedBy: LEB128.self, maxByteCount: 4)` and `read(utf8PrefixedBy:)` inline.
- **Macro records** match the hand-written fixed-record parser instruction for instruction (`@BinaryRecord`'s
  generated code is forced inline; without that, 297 K).

**Bugs in the examples** (reproduced in the ports, so results match): BPList sign-extends 1-, 2-, and 4-byte
integers (sample.plist's `score_m = 240` parses as −16), reads dates as a `Double`'s bits in an `Int64`, and returns
UIDs as data; PCAPNG reads the 6-byte MAC address option as 8 bytes (a well-formed one throws) and traps on an
interface block shorter than 20 bytes. One difference kept: the port decodes BPList's UTF-16 strings big-endian, as
stored (no test file has one).

**Bytes API the ports wanted** (proposed, not added): `@BinaryRecord` in the cursor's byte order (ELF, PCAPNG choose
it at run time); single-byte and reserved fields in records (PNG's IHDR, BPList's trailer, ELF's identification);
integers of a run-time width (`read(UInt64.self, byteCount:)`, signed too); NUL-terminated UTF-8; alignment in
`forEachRecord` (PCAPNG's padded options); a throwing `readSection` for negative computed lengths.

Times aren't reported: the ports were measured while the machine was shared.

## 2026-11-16: byte-aligned cursors (baselines `p4-generic` → `p4-aligned` → `p4-aligned2`)

The Bytes parsers now use `AlignedBytesReader` and `AlignedBytesWriter` (Bytes' byte-only cursors), except one.

| Workload | Change (instructions) |
|---|---|
| QOI, runs written a pixel at a time (tricolor.qoi) | −22.3% (5,874 K → 4,567 K) |
| Zip directory, LZ4, integer runs | unchanged |

**QOI's run-filling decoder keeps `BytesReader`.** With the aligned reader, LLVM nested the run fills' loops
inside the per-pixel loop: +54% on antelope.qoi, +9% on tricolor.qoi (`p4-aligned`). The decoder is generic
over the reader's mode, so each variant uses the faster cursor (`p4-aligned2`).

The tables below predate this change. Details: `../Bytes/Benchmarks/RESULTS.md`, 2026-11-16.

## Results

| Workload | Bytes | `ParserSpan` | Example as published |
|---|---|---|---|
| Zip central directory, 2,000 entries, field by field | **11 µs**, 301 K instr | 23 µs, 461 K | — |
| …each 46-byte header as a sub-cursor/slice | **7 µs**, 199 K | 13 µs, 325 K | — |
| 192 K big-endian `UInt32`s (768 KB) | 10 µs, 197 K | 10 µs, 197 K | — |
| 256 K big-endian 24-bit values | **55 µs**, 1,426 K (`forEach`: 48 µs, 771 K) | 158 µs, 4,461 K | — |
| QOI `antelope.qoi` (1833×1222, 5 MB), same algorithm | 7.9 ms, 129 M | 8.0 ms, 138 M | 35 ms, 764 M |
| …Bytes with run fills (`write(repeating:)`) | **7.6 ms**, 111 M | | |
| QOI `tricolor.qoi` (600×600, 98.5% runs), same algorithm | 215 µs, 5.9 M | **176 µs**, 4.6 M | 4.4 ms, 104 M |
| …Bytes with run fills | **67 µs**, 1.5 M | | |
| LZ4 `swift-help` (10.6 MB from 3.8 MB), same algorithm | 4.2 ms, 63 M, 2 mallocs | 4.5 ms, 66 M, 2 | 189 ms, 3,113 M, 706 K mallocs |
| …Bytes with overrun literal copies | **2.5 ms**, 48 M, 2 | | |
| LZ4 `tricolor.qoi` (22 KB), same algorithm | 8.3 µs, 208 K | 9.3 µs, 218 K | 375 µs, 2,397 mallocs |
| …Bytes with overrun literal copies | **7.2 µs**, 160 K | | |

(QOI and LZ4 rows: 2026-11-09, round 2 of the interleaved runs below.)

"Same algorithm" rows run the example's algorithm with either library reading the input; both write output
with `BytesWriter`. (`BinaryParsing` only parses.) The `…` rows are the Bytes ports as they are now, with
Bytes APIs `ParserSpan` has no counterpart for on the output side; the `ParserSpan` ports are kept as they
were, against the shipping library.

## Why

**Field-by-field parsing: Bytes is 2x faster.** From the generated code, three reasons, each from
`ParserSpan`'s implementation rather than its API shape:

1. **Overflow-checked advance.** After the bounds check, `consumeUnchecked` advances with
   `_lowerBound += MemoryLayout<T>.stride`, a trapping add: `adds` + `b.vs` on every field. The bounds
   check already proves the add can't overflow. Bytes uses `&+=` there, so a field is `add, sub, cmp, b.le`
   and a load, against `adds, b.vs, sub, cmp, b.le` and a load.
2. **Error locations.** Every throw builds a `ParsingError` carrying that site's byte offset, so each
   failing read has its own throw path. The function is 2.6x larger (568 against 220 instructions), and
   register pressure spills the cursor's position to the stack (`stur`/`ldur` in the loop). Bytes' failing
   reads all branch to one shared throw.
   - Bytes gets locations for free: a throwing read consumes nothing, so after `catch`,
     `reader.byteOffset` is where the failing read started.
3. **Out-of-line slicing.** `sliceSpan(byteCount:)` is generic over `some FixedWidthInteger` and wasn't
   inlined: three calls per entry. The call also hides the slice's length from the optimizer, which is
   why reading the fixed 46-byte header as a slice saves `ParserSpan` 29% of instructions, where Bytes'
   sub-cursor (whose length is a visible constant, so every field check folds) saves 34%.

**Standard-width integers: identical.** Both are one check and one load per value, and both loops
vectorize.

**Odd widths: Bytes 2.9x faster (3.3x with `forEach`).** `ParserSpan` reads a 24-bit value with
`byteCount: 3`: it slices off 3 bytes, then folds them in one at a time (`reduce`), about 17 instructions
per value. `Byte3` is two overlapping 2-byte loads and a combine (5.4 per value); `forEach` turns them into
NEON `ld3` (2.9 per value).

**Decoders (QOI, LZ4): about equal; the examples' output handling dominates.**
- **Same algorithm:** within 5% on the large inputs. The work is the decoding, not the reads, and both
  libraries' byte reads compile to a load and a compare.
- **Small QOI image:** `ParserSpan` won by 30% in instructions. The image is 98.5% runs, a path with no
  reads at all, identical in source in both ports. The difference is the whole loop's register
  allocation: the Bytes build keeps the pixel widened to 16-bit lanes and narrows it on every store.
- **The published examples** are 4–42x slower, for reasons outside the parsing library:
  - QOI appends each pixel to a `Data` (`append(_:count:)` through `withUnsafeBytes`), and keeps the
    64-entry cache in an `Array`.
  - LZ4 builds each block in a `Data` and copies every match through a new `Array` (706 K allocations for
    10 MB). The example's own TODOs point at `OutputSpan` for this.
  - The ports write into preallocated memory with `BytesWriter` (16-byte match copies for LZ4) and keep
    the cache in an `InlineArray`.

**A Bytes caveat this exposed.** The first QOI port captured its cursors in the closures passed to
`[UInt8](capacity:)` and `withBytesWriter`, which weren't inlined, so the cursors lived in memory. Both
libraries slowed down, and Bytes more: with its bit offset and bit order in memory, every byte read
re-checked them (`cbz` on the bit offset, the unaligned path's bit-order reload). Keeping the cursors as
locals of one function made both faster (Bytes 9.9 → 7.8 ms, `ParserSpan` 10.6 → 7.9 ms). The README's
caveat about cursors passed `inout` to closures applies, and it applies more to Bytes than to a
byte-only cursor.

## Adopted into Bytes

- **`atomically { }`:** all-or-nothing reads, extending the guarantee that a throwing read consumes
  nothing to several reads (`ParserSpan.atomically`).
- **`read(Int.self, as: Byte8.self, .littleEndian)`:** throws `.invalidValue` instead of trapping when an
  untrusted value doesn't fit (`Int(parsing:storedAsLittleEndian:)`).
- **`ByteGroup.signedInteger(_:as:)`:** sign extension for odd widths
  (`Int32(parsing:endianness:byteCount:)` handles signed types). Our own guide had used
  `Int32(bitPattern: x << 8) >> 8`.

## Considered, not adopted

- **Optional and throwing arithmetic** (`+?`, `*?`, `multipliedThrowingOnOverflow`): useful for
  validating untrusted sizes, but general-purpose, not about reading bytes. The standard library's
  `…ReportingOverflow` covers it.
- **`ParserRange` and `seeking(toRange:)`:** deferred sub-ranges of the input. `Bytes` has `byteOffset`,
  `seek(toByteOffset:)`, and `read(byteCount:)`, and the standard library has `RawSpan.byteOffsets(of:)`.
  NativeZip already uses them for the same pattern.
- **Error locations in the error value:** measured above as part of `ParserSpan`'s 2x. Bytes' cursor
  position is the location already.
- **`#magicNumber("qoif", parsing:)`:** an ASCII magic-number macro. Hex literals of the bytes
  (`0x71_6F_69_66 as Byte4`) now read the same as the file, without a macro.
- **`ExpressibleByParsing`** (`init(parsing: some RandomAccessCollection<UInt8>)`): a convention for types
  that parse themselves from `Data` or `Array`. Bytes takes spans (`data.span`), which every contiguous
  collection now offers.

## What swift-binary-parsing could take from Bytes

- Advance with `&+=` after the bounds check.
- Make `sliceSpan(byteCount: Int)` non-generic (or `@inline(__always)`), so slices inline and their
  lengths fold.
- Odd widths from two overlapping loads instead of a byte loop.
- A shared throw path per function, if error locations can be recovered another way.

## 2026-11-09: current Bytes API, re-check

Baselines `original` (the code before this pass) and `modern` (after), `Tools/bench-table
BinaryParsingComparison original modern`. Same Bytes API as above, swift-binary-parsing still 0.0.4 (the
latest tag), Swift 6.4 (Xcode 27.3). `original`'s times were taken while other agents loaded the machine;
`modern` was re-run alone afterwards, so its times run a median 8.6% faster than `original`'s with
identical instruction counts: that's the machine, not the code. The comparison below is by instruction
and allocation counts, which are stable.

**Bytes side updated** (the `ParserSpan` side and every algorithm unchanged):
- Untrusted sizes read straight into `Int` with `read(Int.self, as: Byte2.self, .littleEndian)` (zip name,
  extra, comment, and extra-field lengths; LZ4 match distance; QOI width and height as `Byte4`
  big-endian), the counterpart of `Int(parsing:storedAsLittleEndian:)` on the `ParserSpan` side. For LZ4's
  8-byte content size this is also a fix: `Int(read(Byte8…))` trapped on a size above `Int.max`; it now
  throws `.invalidValue`.
- Sub-cursors with `readSection(byteCount:)` instead of `BytesReader(read(byteCount:))` (zip header,
  extra field block, each extra field).
- Already current and left as they were: byte-group literals (`0x71_6F_69_66 as Byte4`), bit-field
  subscripts (`first[Crumb.self, at: 6]`, `size[bits: 0..<31]`, `flags[bit: 5]`), `highHalf`/`lowHalf`,
  `forEach(_:_:)` with a byte order, `copy(fromDistance:count:allowingOverrun:)` for LZ4 matches.

**Cost: none.** Every Bytes and `ParserSpan` row has the same instruction and malloc counts in `original`
and `modern` (and as in the table above). `Tools/loops` verdicts are unchanged for every function; the one
structural change is in `LZ4.decodeWithBytes`'s frame-level loop (one more nesting level, 256 → 271
instructions: the content size's new `.invalidValue` throw path), which runs once per block and doesn't
show in the counts. `Tools/calls`: no new runtime calls in the Bytes functions.

**Bytes vs `ParserSpan` now** (instructions; the ratio is `ParserSpan`'s count over Bytes'):

| Workload | Bytes | `ParserSpan` | Ratio |
|---|---|---|---|
| Zip directory, field by field | 301 K | 461 K | 1.53 |
| …fixed-size records | 199 K | 325 K | 1.63 |
| `UInt32` big-endian | 197 K | 197 K | 1.00 |
| 24-bit big-endian, per value | 1,426 K (`forEach`: 771 K) | 4,461 K | 3.13 |
| QOI `antelope.qoi` | 131 M | 138 M | 1.05 |
| QOI `tricolor.qoi` | 6.57 M | 4.59 M | 0.70 |
| LZ4 `swift-help.lz4` | 65 M, 2 mallocs | 66 M, 2 | 1.02 |
| LZ4 `tricolor.qoi.lz4` | 216 K | 219 K | 1.01 |

**The explanations above still hold** (checked in the release object of `Workloads`):
- Trapping adds: `parseWithParserSpan` has 20 `adds` + `b.vs` pairs, `parseWithParserSpanRecords` 2;
  the Bytes functions none.
- Per-site throw paths: `parseWithParserSpan` is 563 instructions against `parseWithBytes`' 219
  (568/220 before), with 8 `stur`/`ldur` stack accesses against none; `Tools/calls` shows 12
  `swift_allocError` and 20 `ParsingError` witness-table accessor call sites in it, against 1 and 3.
- Out-of-line slicing: `specialized ParserSpan.sliceSpan<A>(byteCount:)` is still a call, at 2 call
  sites in each `ParserSpan` zip function.
- 24-bit values: the `ParserSpan` loop is 17 scalar instructions per value; Bytes' per-value loop and
  `forEach` are `vector128`.
- QOI `tricolor.qoi`: the Bytes build's run-pixel loop is 17 instructions (`uzp1.8b` + `fmov` narrowing
  the pixel on every store, and the input's `remainingByteCount >= 8` recomputed each pixel), the
  `ParserSpan` build's 11. Neither the bit-field subscripts nor the `Byte3` read cause it: variants with
  shifts and masks, or three single-byte reads, have the same loop and counts (6.57 M).

**Prototyped Bytes APIs** (measured, then removed; details in this run's API proposals):
- Copying LZ4 literals with a fixed-size move and overrun (`writer.write(from: &reader, byteCount:,
  allowingOverrun: true)`): 65 → 51 M instructions on `swift-help.lz4` (−22%), 216 → 172 K on
  `tricolor.qoi.lz4`.
- Writing a QOI run at once (`writer.write(repeating:byteCount:count:)`): 6.57 → 2.27 M on
  `tricolor.qoi` (−65%), 131 → 106 M on `antelope.qoi` (−19%).
- Both change the decoding algorithm, so they'd have to go into both ports to keep the comparison fair;
  not adopted here.
- An error-location wrapper taking a closure cost 15% (301 → 345 K) because the closure wasn't inlined;
  `catch { throw reader.located(error) }` cost 1.3% (305 K). Wrapping each zip entry in `atomically { }`
  cost 50% (453 K) for the same reason: the closure body isn't inlined, so the cursor lives in memory and
  14 calls to the unaligned slow path appear (see the README's caveat about closures).

## 2026-11-09: run fills and overrun literal copies, Bytes side only (baselines `ab-old-*` → `ab-new-*`)

Bytes now has the two APIs prototyped above, and the Bytes ports use them:

- QOI: a QOI_OP_RUN is one `writer.write(repeating: pixel, byteCount: channels, count: run)`, cut off at the
  end of the image as the pixel loop was. The run counter and its per-pixel `guard` are gone.
- LZ4: literals are `writer.write(from: &reader, byteCount: literalCount, allowingOverrun: true)`: 16-byte
  steps while both cursors have room (most literal runs are under 16 bytes, so one load and one store).

The `ParserSpan` ports are unchanged, against the shipping swift-binary-parsing. To keep a like-for-like
comparison, the previous Bytes algorithm stays as `decodeWithBytesPixelRuns` and
`decodeWithBytesExactLiterals`, benchmarked as "Bytes, pixel-at-a-time runs" and "Bytes, exact literal
copies", which is what the "ParserSpan, same algorithm" rows now compare with. Each pair shares one
`@inline(always)` body with a constant flag. For LZ4, LLVM merged the two wrappers into one function and
specialized the block decoder's closure once with the flag as a run-time argument (both variants then tested
it per sequence), so the flag is passed as a literal at each inlined call inside the closure; it's now
tested once per block. QOI's two variants compiled separately.

Interleaved runs of the previous commit's tree (`ab-old-*`) and this one (`ab-new-*`), two rounds; times
are round 2, instructions exact minimums from the baselines:

| Workload | Bytes before | Bytes now | Change | Bytes, same algorithm as before | `ParserSpan` |
|---|---|---|---|---|---|
| QOI `tricolor.qoi` | 6.57 M, 227 µs | 1.52 M, 67 µs | −77% instr, −70% time | 5.87 M, 215 µs | 4.58 M, 176 µs |
| QOI `antelope.qoi` | 130.4 M, 7.85 ms | 111.2 M, 7.64 ms | −15%, −3% | 128.6 M, 7.87 ms | 137.7 M, 7.96 ms |
| LZ4 `swift-help.lz4` | 64.9 M, 4.36 ms | 48.1 M, 2.53 ms | −26%, −42% | 62.7 M, 4.16 ms | 65.8 M, 4.51 ms |
| LZ4 `tricolor.qoi.lz4` | 216 K, 8.3 µs | 160 K, 7.2 µs | −26%, −13% | 208 K, 8.3 µs | 218 K, 9.3 µs |

Compared with the prototypes: QOI `tricolor.qoi` 2.27 → 1.52 M (the run fill stores 16 bytes at a time
where the prototype stored 8), LZ4 51 → 48 M (one 16-byte move where the prototype used two 8-byte stores).

The same-algorithm Bytes variants also moved, with no change to their decoding source: the same code now
compiled in a different place (inlined from the shared body, next to its other variant).
- LZ4 exact literals, 64.9 → 62.7 M (−3.4%). Not from Bytes' new inline copy of 33–64-byte spans: both
  LZ4 ports call `write(_: RawSpan)` out of line (`Tools/calls`), and the `ParserSpan` port, whose literals
  take the same call, moved −0.1%.
- QOI pixel-at-a-time runs, `tricolor.qoi` 6.57 → 5.87 M (−11%), `antelope.qoi` −1.4%: the run loop the
  earlier analysis found to be the gap to `ParserSpan` (register allocation) compiled differently. It
  remains 1.28x `ParserSpan`'s instructions on `tricolor.qoi`.

So the "before → now" columns above include a few percent of layout change; the "same algorithm" column is
the clean measure of what the new APIs give (QOI `tricolor.qoi` 5.87 → 1.52 M, LZ4 62.7 → 48.1 M).

Later again (baselines `bcd2-old-*` → `bcd2-new-*`): Bytes' `write(_: RawSpan)` is now inlined (it was a
call per literal run, in both LZ4 ports, since both write output with `BytesWriter`); the Bytes LZ4 port
builds its output with `append(byteCapacity:) { (writer) throws(BytesError) in … }`; the Bytes zip-directory
port reads extra fields with `read(sectionPrefixedBy:)`, which now checks the length once. The
`ParserSpan` source is unchanged, but its output side changed with Bytes:

| Workload | Instructions | Time (rounds 1 / 2) |
|---|---|---|
| LZ4 `swift-help.lz4`: Bytes | 48.1 → 46.0 M (−4.4%) | −6% / +6% (noise) |
| …Bytes, exact literal copies | 62.7 → 49.6 M (−21%) | −10% / −8% |
| …`ParserSpan` | 65.8 → 55.5 M (−15.6%) | −10% / −11% |
| LZ4 `tricolor.qoi.lz4`: Bytes / exact / `ParserSpan` | −4.6% / −21% / −16% | 0% / −15% / −7 to −11% |
| Zip directory: Bytes | 300.6 → 298.6 K (−0.7%) | within noise |
| Zip directory: `ParserSpan`, fixed-size records (both) | unchanged | unchanged |

So the LZ4 `ParserSpan` rows above now measure `ParserSpan` input with a faster Bytes output side than
before; the like-for-like comparison is the same-algorithm Bytes row (49.6 M) against `ParserSpan`
(55.5 M).

Later the same day (baselines `fu3-old-*` → `fu3-new-*`): Bytes builds the run fill's 16-byte pattern with
two multiplies instead of 128-bit doubling, and copies matches 2–7 bytes back as runs. QOI `tricolor.qoi`
(Bytes): 1.52 → 1.32 M instructions (−13%; its time moved with the run's drift, −8 to −10% on every row,
`ParserSpan` included). `antelope.qoi` −0.2%; LZ4 ±0.7% (few of its matches are under 8 bytes back). The
`ParserSpan` and same-algorithm rows are unchanged.

Untouched rows (the published examples, every `ParserSpan` row) moved under 0.5% in instructions and
within ±6% in time.

## 2026-11-10: Bytes' conveniences in the Bytes ports (baselines `conv-old-*` → `conv-new-*`)

The `ParserSpan` ports are unchanged. In the Bytes ports: the zip directory's extra fields with
`forEachRecord(tag:length:_:_:)` and the timestamp with `readSigned(_:_:as:)` (the fixed-size-record
variant, `readSigned` only), and LZ4's frame-descriptor check as two `matches(_:mask:)` (version 01,
reserved bits clear, independent blocks) instead of six field tests.

| Workload | Instructions | Time (rounds 1 / 2) |
|---|---|---|
| Zip directory: Bytes | 298.6 → 284.6 K (−4.7%) | −2.0% / −4.9% |
| Zip directory, fixed-size records: Bytes | unchanged (198.6 K) | within noise |
| LZ4, both inputs, Bytes and exact-literals ports | unchanged (±32 instructions) | within ±3% (one +10.5% round) |
| Every `ParserSpan` row and the published examples | within 0.1% | within noise |

So the zip-directory comparison is now 284.6 K (Bytes) against 460.6 K (`ParserSpan`). `forEachRecord` is
the same algorithm as the loop it replaces (tag, length, all of the value or an error), written once: the
record loop got cheaper because it checks the header once and doesn't go through
`read(sectionPrefixedBy:)`. The same change could be made to the `ParserSpan` port with its own API.

## 2026-12-05: the M3 Ultra benchmark pass (baselines `m3u-1205-before` → `m3u-1205-after`)

Dependencies at their latest versions (swift-binary-parsing among them), Bytes after its 2026-12-05 pass
(`../Bytes/Benchmarks/RESULTS.md`). Instructions, every row: only "MQTT PUBLISH stream: Bytes" moved more than 2%
(3.08 M → 2.98 M, −3.2%); the `ParserSpan` rows didn't move. Not traced: Bytes' readers changed only by
`@export(implementation)` and the bounds checks, so one of them changed what this client compiles.

## 2026-12-06: the parsing plan's adopters (baselines `bpc-1206-final`, `bpc-1206-final-elf` → `parsing-1206-after`)

The 2026-12-06 parsing work: the ELF port switches byte order by converting the identification's
cursor (`LittleEndianBytesReader(reader)`, the new mode conversion) instead of a second reader at offset 16; the
PCAPNG port pads packets with `skip(toMultipleOf: 4, relativeTo: blockStart)` (a new test puts a 13-byte block before
the packets, so padding counted from the file's start fails it; it did, with the origin removed). `readArray(of:)`
wasn't adopted for ELF's tables: the port builds the example's types, so it would need a second array.

Instructions: ELF `swift-help` 10,000 → 8,975 against `bpc-1206-final` (9,013 in the ELF-only run COMPARISON.md
quotes, so −0.4% there); ELF `helloworld` 4,951 → 4,911; section names 23 K → 22 K; MQTT PUBLISH stream 2,902 K →
2,857 K (−1.6%); PCAPNG within 0.1%. Every other row within ±1% (the examples' own rows too, apart from PNG
`tricolor.png`'s 33 K → 32 K, rounding). COMPARISON.md's tables stand.

## 2026-12-28: `swift-help.lz4` made by lz4 1.12

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, no other builds running. Baselines `lz4-111-file` (`TestData`'s file) and `lz4-112-file` (the same text through 1.12 with `-9 -B7 -BI`: 3,766,659 bytes, 3,766,106 before). The same for every port, within 2% of time and 0.1% of instructions:

| | Instructions | Cycles | Time |
|---|---:|---:|---:|
| Bytes | 47 M | 11 M | 3.4 ms |
| Bytes, exact literal copies | 45 M | 14 M | 4.5 ms |
| `ParserSpan`, same algorithm | 57 M | 16 M | 5.1 ms |
| swift-binary-parsing's example | 3,093 M | 787 M | 248 ms |

The options are named in the generator now: 1.12's default links blocks, which none of these ports reads.
