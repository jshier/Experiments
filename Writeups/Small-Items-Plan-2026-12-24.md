# Plan: the ZIP symlink, x86 filters, Mac dates, and shared helpers (2026-12-24)

Items F1, P2, P3, and A1 to A6 of `Survey-2026-12-24-Evening.md`. Foundation's removal (P1, P4) waits.

## F1. A ZIP symlink that can't be read has no target

`ZipReading.catalog`: `target = bytes` only when `zip.contents` returned. Test: a symlink with a wrong CRC, one cut short, and an encrypted one with the wrong password are listed as links without a target, the listing itself goes on, and reading
the link gives the error; what `Links.swift` and `ExtractionSelection.swift` do for a link without a target is checked by a test too (a followed link that can't be read, a selection through it).

## P2, P3. The x86 filters look for the next opcode 16 bytes at a time

- `X86Calls` (BytesCompression, now internal) becomes the one place that finds opcodes: `next(in:from:limit:)`, the position of the next E8 or E9, and `nextBranch(in:from:limit:)`, the same with 0F 8x (BCJ2's), both over `ByteLanes`, both used by
  `forEach` or its peers rather than a second loop. Public, since Native7z is another package; `@inlinable` only if a probe shows that it matters.
- Native7z `Filters.x86`: the byte loop becomes `next`. Nothing else changes: the mask of the last three bytes comes from the distance between opcodes, as now. `allowed` and `bitNumber` are arrays made per call: bits of an integer constant instead, if the
  machine code shows them.
- `BCJ2Stream.read`: finds the marker first, then appends the run before it whole, in place of a byte at a time.
- Tests: against the code as it was (kept in the test), on random bytes rich in E8, E9, 0F, 8x, 00, FF; an opcode at every offset round a 16-byte block, the buffer's end, and a call's boundary; every split of a stream in two; `state` compared too.
- Done when: `Tools/loops` says `vector128`; instructions a byte at most 2.5; `Native7z`'s suite and thresholds hold; the numbers are in `Native7z/RESULTS.md`; a codegen gate.

## A1. Mac dates without `mktime`

`Timestamp(macLocal:)` reads the wall time in `TimeZoneRules.current`. `current` costs two `getenv`s, a lock, and a copy, so a listing keeps a converter, as ZIP's does: `DOSTimeConverter`'s kept period is what both need, so it moves to one type (`LocalTimeConverter`: wall-clock
seconds to UTC, the zone read when first needed) that `DOSTimeConverter` holds and StuffIt's listing, MacBinary, AppleSingle, and the split files use. The one-off `Timestamp(macLocal:)` stays, over the same code.

What may differ: times a transition skips or repeats. `mktime` with `tm_isdst = -1` decides those its own way; ZIP's dates follow `Calendar`. First find out what `mktime` does and how often the two differ (every zone, every transition from 1904 to 2040, a second either side); then keep one
rule for all formats (the one ZIP has) unless unar or `macbinary` answers otherwise for a real file, and write down which. Also `mktime`'s -1, and dates past 2038 (a `UInt32` from 1904 ends in 2040).

Done when: the differential test passes everywhere but the times listed; listing 20,000 dated entries costs within 20% of undated ones; mallocs unchanged.

## A2 to A6. Helpers

| | What | Where it goes |
|---|---|---|
| A2 | `append(copying:)`, which exists, at the sites that write `withUnsafeBytes { append(contentsOf:) }` | Sources and tests |
| A3 | `UnsafeMutableRawBufferPointer.withOutputRawSpan(_:)`: a span over the buffer, `body`, then `finalize`, **on a throw too**; returns the count and the body's result. The sites in Sources that build `OutputRawSpan` by hand use it. Tests and benchmarks may keep theirs, unless a shared helper there already wraps it | Bytes |
| A4 | `UInt8.isASCIIBlank` (space, tab), `RawSpan.trimmingASCIIBlanks()`; the private predicates and trims that mean exactly that use them; digit, letter, and hexadecimal tests and digits written by hand use `ASCII.swift`'s | Bytes |
| A5 | swurl's calendar arithmetic (`UTCTime.swift`, `LooseDate.swift`) on `UTCDateTime` | swurl |
| A6 | Endian builders, `removeOutput()`, and a second `SplitMix64` in tests and benchmarks: the support products' | `BytesTestSupport` and peers |

A site changes only if it means the same: curl's leniencies differ on purpose, and a hot loop changes only if its instructions don't rise. Each new function has tests and docs. Done when: every package builds without warnings, suites and thresholds as before, and the count of `unsafe`s removed is recorded.

## Order

Two clones: F1, P2, P3, A1 in one; A2 to A6 in the other; merged as patches, checked together.

## Outcome (2026-12-25)

All merged. Not done: `Tools/calls` on the hot sites of A3 (`ForkReader`, `ChunkedDecompressor`, `ParallelBlockDecoder`); their benchmarks' thresholds hold.
