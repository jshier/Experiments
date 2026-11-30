# Step 8: the record macros' expansions, and the records they unlock (plan, 2026-11-28)

Step 8 of `Archives-Plan-2026-11-27.md` (§8), Open-Items 30–31, the survey's ranking (`Bytes-Survey-2026-11-24.md`,
"Macros"). Each expansion lands with the records it unlocks, migrated and measured; a record that gets slower stays by
hand. HTTP/2, TLS, and MQTT records wait for their own work. Revised after an adversarial review (below): 16 findings,
all accepted.

## Where things are

- **The macros** (`Bytes/Sources/BytesMacros`, plugin `BytesMacrosPlugin`, ~660 lines): `@BinaryRecord(order)` and
  `@BinaryRecord` (the cursor's order) over `@Field(ByteN.self)` / `@Field(ByteN.self, expecting:)` fields, nested
  `FixedSizeBinary` records, `Padding<G>`/`Reserved<G>`; `@BitFields(Byte|UInt8|UInt16|UInt32|UInt64[, order])` with
  `@Flag`/`@Field(bits:)`, `reserved:`. Generated code is `@inline(__always)` (`@inlinable` when public); records read
  their bytes with one bounds check and consume nothing when they throw. Tests: `BytesMacrosTests` (MacroTesting
  snapshots, diagnostics, usage round trips).
- **Users today**: NativeZip (`CentralDirectoryHeader`, `DOSTime`, `DOSDate`, `ExtendedTimestampFlags`), NativeAEA
  (`PrologueHead`, `RootHeaderRecord`, `SegmentSizes`, `XARHeaderRecord`), BinaryParsingComparison. Nobody uses the
  generated `write(to:)`. NativeZip reads the central directory entry's name, extra field, and comment by hand from its
  three lengths and maps `BytesError`s generically (`zipError`); NativeAEA catches each record's `BytesError` into one
  `AEAError` (in untyped `do {}` blocks, which box), keeps `compression`/`checksum` as `UInt8` to re-read them for its
  own errors, splits `profileWord` by mask in three places, and checks ranges and XAR's version afterwards.
- **swift-syntax is built from source**: SwiftPM's prebuilts are on by default, but none exists for this toolchain
  (`.build/prebuilts/swift-syntax/603.0.2` is empty; `swift-syntax.build/{Debug,Release}` in every client's `.build`).
  A clean release build of a client takes ~3 minutes, and every debug↔release alternation rebuilds it.
- **Baselines** `macro-before` (instructions): NativeZip "Parse central directory (2,000 entries)" 4.32 M, "Locate
  2,000 payloads" 3.30 M; BinaryParsingComparison "Zip directory, macro records: Bytes" 199 K (equal to its
  hand-written fixed-record parser); NativeAEA "Parse headers: synthetic segment 0" 75 K, "Open and verify: synthetic"
  1.85 M (ECDSA and HMACs: blind to its records).

## Review (2026-11-28): 16 findings, all accepted

Probes in `~/Scratch/macros-review.noindex/probe/` (a package on the real Bytes, with a stub plugin).

| # | Finding | Change |
|---|---|---|
| 1 | A `~Escapable` record of 17 integers and 3 `RawSpan`s is stored to the stack each iteration and destroyed through its value witness (`outlined destroy`, `blr`), in its own module too: 66–67 instructions plus a call against today's 42 and none (confirmed: `Tools/calls`). Small span structs (≤ 3 spans and an `Int`) are clean | The fixed part stays an escapable record; the trailing parts come back as a separate small generated `~Escapable` struct read with one summed check. Gated on a probe: no `outlined destroy`, no more instructions than today |
| 2 | Prebuilts are empty: swift-syntax builds from source (~3 min, again on each configuration flip) | Decision 1 settled without measuring: no `BytesMacros` in BytesCompression, Disk, Native7z, NativeMacEncodings |
| 3 | `encoded()` and `Byte3` storage have no clients without decision 1 | Not built; the clients' duplicates consolidated by hand, measured (shared helpers have moved register allocation before: LESSONS) |
| 4 | A throwing tar magic rejects v7 headers (no magic, accepted by checksum); the walker doesn't check the version bytes; 12 span fields are finding 1 again | No tar migration |
| 5 | cpio's name is read in stages across chunks (bounds on `nameSize`, then availability, carrying the rest), which a throwing record can't express | cpio records cover the magic and the numbers only; the hex reader ships on its own, first |
| 6 | AppleDouble's `ATTR` entries align to the file's absolute offset, not the record's | No alignment feature (no client left) |
| 7 | "Open and verify" and the extraction rows can't see a header; "Parse headers" and "Locate" don't run generated code today | Item 30 judged on the two rows that do; parse-only rows for odc and newc before migrating them; once-per-file records judged by static counts in `@inline(never)` wrappers plus `Tools/calls` |
| 8 | No test pins most of NativeAEA's header errors; generated checks would change their order | Pin every error first; keep today's order (through `validate()` where needed) |
| 9 | A nested `@BitFields` failure can't carry the raw profile `.unsupportedProfile(Int)` needs | `profileWord` stays a raw `UInt32`, with computed `profile` and `scryptStrength` |
| 10 | One branch can't say which field of a merged run failed; gzip's errors differ and its header is resumable | A run reports its first field (`.mismatch`); a field can opt out of merging; gzip isn't a candidate |
| 11 | Widths 3, 5–7 through `ByteN` are two overlapping loads | One 8-byte load inside the record, masked (or ending at the run's end, shifted); one-of is one load and n compares |
| 12 | `~Escapable` types can't conform to `BinaryWritable`/`FixedSizeBinary` | The trailing struct is read-only, generated without those |
| 13 | `RecordFailure<Field>: Error` warns unless `Field: Sendable` | Constrained; generated `FieldName` is `Sendable` |
| 14 | Old parsers in test targets break "tests import plainly" | ZIP's public reference parsers (`entriesUsingByteReader`, `payloadCountUsingByteReader`) are the differential; elsewhere a `package` reference function stays until the differential passes; compare verdict classes, not what's consumed on a throw |
| 15 | Migration agents would build against a Bytes being edited | No migration agents: the scope is small enough to do in order |
| 16 | `ascii: "ustar\0"` needs escapes decoded; one-of on a `Magic` property; trivial getters left as calls after forcing inlining (LESSONS) | Escapes decoded and tested, non-ASCII diagnosed; one-of may store nothing; `Tools/calls` checks for any call, and the debug build time is compared |

What held up: every proposed attribute form type-checks alongside the existing `@Field` overloads (probe compiled and
ran); a `Magic` type and a `Magic` macro coexist; a `BinaryParsableView: ~Escapable` protocol with a generic `read(_:)`
works on the real reader (typed throws, `Mode`, `do throws` + rewind) without ambiguity; AA01/YAA1 errors are
unchanged by a one-of; ZIP's local header fits; the hand-consolidation fallback is sound.

## Decisions

1. **Only NativeZip and NativeAEA migrate** (they already build swift-syntax). BytesCompression, Disk, Native7z, and
   NativeMacEncodings stay off `BytesMacros`; their duplicated headers get one hand-written type each (phase 6).
2. **Item 30: `@inline(always)` against `@inline(__always)` in generated code**, built side by side in one interleaved
   run, judged on NativeZip "Parse central directory (2,000 entries)" and BinaryParsingComparison "Zip directory, macro
   records: Bytes" (instructions; times only within the run), with `Tools/calls` on both parse functions finding no
   call left (not just `init(parsing:)`: trivial getters too), and the debug build time of NativeZip compared. A tie
   keeps `@inline(always)` (a guarantee, which survives a caller's loop growing).
3. **`@Magic`: constants that store nothing**, on a property of a new zero-size `Magic` type (Bytes, `@frozen`,
   `BitwiseCopyable`, `Sendable`), defaulted in the memberwise initializer.
   - `@Magic(ascii: "xar!")` (escapes such as `\0` decoded; non-ASCII is a diagnostic), `@Magic(bytes: 0x1F, 0x8B)`,
     `@Magic(Byte4.self, 0x0403_4B50)` (an integer in the record's byte order; a diagnostic in a cursor-order record).
   - **One-of**: `@Magic(oneOf: "AA01", "YAA1")`, all the same width (a diagnostic otherwise), on a `Magic` property
     (stores nothing; writes the first) or an `Int` or `Int`-raw-valued enum (the alternative's index; written back).
     One load, n compares.
   - **Merging**: adjacent single-constant magics and `expecting:` fields are checked with one load where the run fits
     in 8 bytes (an 8-byte load inside the record, masked, or ending at the run's end and shifted; two loads up to 16),
     one branch, throwing `.mismatch`; an `expecting:` field in a run is assigned its literal.
     `@Field(…, expecting: …, merging: false)` and `@Magic(…, merging: false)` opt out.
   - Migrations: `CentralDirectoryHeader`'s signature, the ZIP EOCD and ZIP64 locator and record (new records; the EOCD
     comment stays outside, read leniently), the ZIP local header (new record, `Padding` for what's skipped), AEA
     `PrologueHead`, `XARHeaderRecord`, the Apple Archive entry prefix (one-of on a `Magic`; judged on "Parse headers",
     which runs it).
4. **Trailing parts** (gated). `@Trailing("nameLength", "extraLength", "commentLength")` on a record (names of earlier
   integer fields, checked by the macro; at most three) generates a nested `struct Trailing: ~Escapable` of `RawSpan`s
   and `func readTrailing<Mode>(from reader: inout GenericBytesReader<Mode>) throws(BytesError) -> Trailing`: the
   lengths summed (plain `&+` for fields up to `Byte4` wide, which can't overflow `Int`, commented; checked adds
   otherwise), one `read(byteCount:)`, sliced. The client reads the header, then its trailing parts. **First task: the
   probe** on the real reader, in the ZIP directory loop's shape: no `outlined destroy`, no call, instructions at most
   the hand-written loop's. If it fails, the feature isn't built.
   - Migration: the ZIP central directory entry (name, extra, comment), judged on "Parse central directory" and against
     `entriesUsingByteReader`.
5. **Validation, and the client's errors.**
   - `@Field(Byte4.self, in: 1..<(1 << 31))`: a range per integer field, throwing `.invalidValue`.
   - A `func validate() throws(E)` the struct declares is called last by the generated initializer.
   - `@BinaryRecord(.littleEndian, throwing: AEAError.self)` generates `init(parsing:) throws(E)` instead of the
     `BinaryParsable` conformance (such records are top-level: `try R(parsing: &reader)`), and requires a
     `static func error(_ failure: RecordFailure<FieldName>) -> E`. The macro generates `enum FieldName: Sendable` (not
     `Field`, which would shadow the attribute); `RecordFailure<F: Sendable>` (Bytes) is `.truncated`,
     `.mismatch(F)`, `.invalidValue(F, raw: UInt64)`. Enum fields become enums again. Failure paths are cold, out of
     line. Checks run in field order; `validate()` holds any check whose order matters.
   - **First**: tests pinning every NativeAEA header error (`unsupportedProfile`, `unsupportedCompression`, checksum
     mode, root header sizes, the segment cap, scrypt strength, XAR's version, header size, and message), including a
     header with several faults, so the order is pinned too.
   - Migrations: `RootHeaderRecord`, `PrologueHead` (`profileWord` raw, with computed `profile`/`scryptStrength` used
     in all three places), `XARHeaderRecord`, `SegmentSizes`; the untyped `do {}` blocks around them go. Context checks
     (XAR's sizes against the file) stay in the client.
6. **ASCII numbers.**
   - **First, on its own**: Bytes' `read(_:asciiHexDigits:)` (both cases, 1–16 digits, one 8-byte load per 8 digits,
     SWAR as the octal reader), and the writers `write(_:asciiOctalDigits:)`, `write(_:asciiHexDigits:)`. newc's hand
     hex loop moves to it, measured on a new parse-only newc row.
   - `@Field(octal: 6) var mode: Int`, `@Field(hex: 8) var inode: Int`.
   - cpio odc and newc fixed parts become records (magic or one-of, the numbers), the walker keeping the staged name,
     bounds, carry, NUL check, and link target. Parse-only rows for odc and newc over a decoded buffer, added before.
7. **Hand consolidation** in the packages off the macros, each a `FixedSizeBinary` type written once, read (and written
   where an encoder builds it) through `BinaryParsable`/`BinaryWritable`, measured on its rows: zstd's block header (4
   copies + encoder), LZMA2's chunk header (3, one in Native7z), the `bvx*`/`bv4*` block headers (4–5), xz's stream
   footer (3). A consolidation that costs instructions on a hot row stays as copies.
8. **Not built**: conditional fields, TLV unions, odd-width storage, `encoded()`, alignment, tar. The candidates and
   why are recorded in the outcome.
9. **Every migration**: instructions on its rows equal or lower (a row that runs it; static counts in `@inline(never)`
   wrappers for once-per-file records), mallocs unchanged (thresholds pass), `Tools/calls` on the parse function finds
   no call, `swift_allocObject`, or `outlined destroy`. Errors unchanged, as pinned by tests.

## Tests

- **Expansion snapshots** for each new form (magic single, escaped ASCII, bytes, integer, one-of on `Magic` and on an
  enum, a merged run with an `expecting:` field, an opted-out field; trailing parts with `Byte2` and `Byte8` lengths;
  ranges, `validate()`, client errors; octal and hex fields). **Diagnostics** for each misuse (one-of widths differ,
  integer magic in a cursor-order record, non-ASCII, trailing name missing, later, or not an integer, more than three
  trailing parts, octal over 21 or hex over 16 digits, `throwing:` without `error(_:)`).
- **Usage**, compiled and run: round trips (parse → write → same bytes) for every escapable record; every truncation
  cut throws `insufficientData` (or the client's `.truncated`) and consumes nothing; each magic byte flipped throws at
  the run's site; each one-of alternative; trailing sums at `Int.max` throw, never trap; every octal and hex digit and
  an invalid byte at each position, both cases, near the end of the data and at a bit offset; ranges at their bounds;
  each client failure maps with its raw value.
- **The hex reader**: the octal reader's tests mirrored (every digit count, both load paths, the slow path), a
  benchmark row, `Tools/calls` clean on its fast path.
- **Migrated records**: the clients' suites, the pinned errors, and differentials: ZIP against its reference parsers
  over every truncation and single-byte mutation of real directories (bulk); cpio against a `package` reference of
  today's field parsing kept until the differential passes; verdict classes compared.
- Each new check broken once to see its test fail.

## Order

0. Done: baselines `macro-before`; decision 1 (prebuilts).
1. Item 30 (decision 2).
2. The hex reader and writers (decision 6, first part), with the newc and odc parse-only rows.
3. `@Magic` (decision 3) and its migrations.
4. Trailing parts: the probe, then (if it passes) the feature and the ZIP entry (decision 4).
5. Validation and client errors (decision 5): pinned errors first, then the feature, then the AEA and XAR records.
6. Octal and hex fields, cpio's fixed parts (decision 6).
7. Hand consolidation (decision 7).
8. Records: PACKAGES.md, Bytes' DocC check (new public API), LESSONS, RESULTS, Open-Items 30–31, the Archives plan's
   step 8; SwiftFormat; every client and the app built without warnings; the full suites.

## Progress

- **Phase 1 (item 30), done.** The generated members are `@inline(always)`: "Zip directory, macro records: Bytes" 199 K →
  199 K, NativeZip "Parse central directory" 4.321 M → 4.334 M (the unchanged ByteReader rows moved ±0.3% too: noise).
  But `Tools/calls` found `reader.read(CentralDirectoryHeader.self)` still a call (`specialized GenericBytesReader.read`):
  with the record's initializer forced into it, Bytes' generic `read(_:)` wrapper had outgrown its `@inline(__always)`
  hint. Everything in `BinaryRecords.swift` is `@inline(always)` now: no call left, 4.301 M (−0.5% from `macro-before`),
  "Locate" unchanged (3.297 M; it doesn't use records). Debug build after touching `ZipRecords.swift`: 3.15 s either way
  (the first build after a plugin change is 5–7.6 s for both). Baselines `macro-p1`, `macro-p1b`.
- **Phase 2 (hex reader), done.** `read(_:asciiHexDigits:)` (SWAR: digits `(b ^ 0x30) + 0x76`, letters
  `(b | 0x20) ^ 0x60` in 1…6, values `(b & 0xF) + 9 × bit 6`, combined by shifts of 4, 8, 16), `write(_:asciiOctalDigits:)`,
  `write(_:asciiHexDigits:uppercase:)`; every byte at every position on all three paths tested (broken once: `:` accepted,
  failed). Bytes "ASCII: 260,000 hex fields": 44 M → 9.1 M instructions, 11.6 ms → 0.52 ms against a digit-at-a-time
  `switch`. The reader stayed a call at its 12 sites in newc's parser under `@inline(__always)` (it's three paths, unlike
  the octal reader): `@inline(always)`. New rows "Parse headers: cpio odc/newc 4,000" (`macro-before` re-taken with them):
  newc 8.81 M → 2.50 M instructions (−72%), 965 → 136 µs (−86%); odc unchanged (1.045 M). New `CpioHeaderTests`:
  newc fields in both cases, crc's check, a non-hex byte at every position of every field.
- **Phase 3 (`@Magic`), done, without merged runs**: no record in NativeZip or NativeAEA has adjacent constants (each
  has one signature), so merging has no client and wasn't built. Forms: `ascii:` (escapes decoded through SwiftParser's
  `representedLiteralValue`; non-ASCII diagnosed), `bytes:`, `(ByteN.self, value)` in the record's order, `oneOf:` on a
  `Magic`, `Int`, or `Int`-raw enum. Each constant is emitted as `ByteN(littleEndian: 0x…)`, which folds; one-of is
  `==` chains (a `case` pattern would read `as` as a cast). Tests: snapshots, 8 diagnostics, usage (every spelling round
  trips; every byte of every magic flipped throws `.mismatch` consuming nothing; every truncation; each alternative;
  cursor-order records); the byte order broken once: three usage tests failed. Migrated: `CentralDirectoryHeader`,
  `PrologueHead`, `XARHeaderRecord`; new records `LocalFileHeader`, `EndOfCentralDirectory`, `Zip64Locator`,
  `Zip64EndOfCentralDirectory` (NativeZip) and `EntryPrefix` (Apple Archive's one-of). Rows unchanged to the instruction:
  "Parse central directory" 4.301 M, "Locate" 3.297 M, "Parse headers: synthetic segment 0" 75 K, odc 1.045 M;
  NativeZip's 81 and NativeAEA's 117 fast tests pass. Baselines `macro-p3`.
- **Phase 4 (trailing parts): not built.** The gate's probe, the generated shape written by hand in NativeZip (a nested
  `~Escapable` `Trailing` of three `RawSpan`s, `readTrailing(from:)` with one summed `read(byteCount:)`), was clean (no
  `outlined destroy`, no call) but saved 12 K of 4.301 M instructions (−0.3%, 6 of ~2,150 per entry, which name decoding
  and the extra fields dominate): the untouched ByteReader row moved −0.3% in the same run. One client and no
  measurable gain: reverted, the feature not built. Baseline `macro-p4-probe`.
- **Phase 5 (validation, client errors): the errors pinned; the feature not built.** Worked through on its clients, it
  pays nothing: keeping the root header's error order (compression, checksum, sizes, segment cap; review finding 8)
  puts every range in `validate()`, so `in:` has no user, and the mapping function a client would write
  (`error(_ failure:)`) is as long as the re-reading it replaces (~15 lines); XAR's and the segments' remaining checks
  need the file or the stream. A new code-generation mode, `RecordFailure` in Bytes, and their tests for no net gain:
  not built. Done instead: `HeaderErrorTests` pins every root header, prologue, and XAR header error and which wins when
  a header has several faults (the review found only two pinned), and AEAFormat's six untyped `do {}` blocks around
  record reads are `do throws(BytesError)` (an untyped `do` boxes what it catches).
- **Phase 6 (ASCII number fields), done.** `@Field(octal: N)` (1–21) and `@Field(hex: N)` (1–16) on integer properties,
  read and written through Bytes' digit readers and writers; snapshot, two diagnostics, a usage record (round trip,
  either case, a bad digit at each position throws `invalidValue` consuming nothing, too many digits not written). cpio
  odc's fixed part is `OdcHeader` (the magic and ten octal fields), the walker keeping the staged name, bounds, and mode
  check: "Parse headers: cpio odc 4,000" 1.045 M → 1.045 M. newc stays by hand (on the hex reader): a record would read
  its check field, which newc leaves unchecked. Baseline `macro-p6`.
- **Phase 7 (hand consolidation), two of four.** `ZstdBlockHeader` holds the block header's layout (last bit, type,
  size) for the two decoders, the frame walker, and the encoder, each still loading or storing its 3 bytes its own way
  (span, pointer, array, staging); `XZStreamFooter` reads and checks the footer (magic, CRC, reserved byte: the same
  errors in the same order) for `checkFooter`, the block finder, and the size estimate (which now also rejects a
  footer whose CRC fails: an estimate, `nil` there means no reservation). zstd's 33 and the xz/LZMA/block suites' 79
  tests pass. The small zstd decode rows (L3 at 1–64 KB, L19 at 4 KB; baseline `consolidate-zstd` against
  `step6-zstd-window-new`) are all equal or lower, by a flat 1–2 K that one block header per input can't explain
  (process noise under 100 K, or other changes since 2026-11-27): no cost. Not done: the LZMA2 chunk header's three copies and the `bvx*`/`bv4*` headers' four share only offset
  arithmetic (two lines a site); each puts its checks in a different order (dictionary-reset state, properties,
  input in stages, needs-more-input), which decides the error a damaged stream gets, so a shared type would save
  little and move errors.

- **Review of the changes (2026-11-28): 6 findings, all accepted** (probes `~/Scratch/macros-review2.noindex/probe/`;
  the hex reader held against a digit-at-a-time reference over 11.9 M cases, the writers over 48,603):
  1. *Major*: an integer magic's bytes followed the order argument's text (`hasSuffix("littleEndian")`), so
     `@BinaryRecord(fileOrder)` with a constant wrote it big-endian. Now `ByteN(value, order)`, whatever the order
     expression is (it folds). Test: a record ordered by a constant, a big-endian PNG signature; broken once, failed.
  2. Generated locals could collide with properties (`record`, `writer`, `kindIndex`; and the unqualified `Magic()`):
     now `__reader`, `__writer`, `__start`, `__record`, per-field locals `<field>__…`, writes through `self.`, magics
     assigned `.init()`. The first fix (`__<field>`) collided again for a field named `record`: the new test caught it.
  3. Duplicate one-of alternatives broke the round trip: diagnosed.
  4. newc's parser keeps calls to the reader's initializer and span getters (it outgrows the inliner's limit): taking
     its 104 bytes as records do measured +3.1% with the same calls, so reverted; the comment that claimed folding
     corrected.
  5. Apple Archive's prefix in 4–5 bytes with a wrong magic is now "truncated header" (was "no entry magic"; the
     walker always passes 6): accepted and pinned (`HeaderErrorTests.entryPrefixErrors`). The ZIP64 record's signature
     within 56 bytes of the end is now `.truncated` rather than `.badSignature` (hostile files only): accepted.
  6. Test gaps filled: widths 3, 5, 7, 9, 16; cursor-order records written by both cursors with every new field kind;
     the writers' 63-bit and 64-bit limits; hex overflow on the one-load path and a bad byte at a bit offset.

- **Phase 8 (records), done.** LESSONS ("The record macros' expansions"), RESULTS (NativeAEA, NativeZip, Bytes,
  BytesCompression), PACKAGES.md, Open-Items 30–31, the Archives plan's step 8; Bytes' DocC links checked (no broken
  ones); SwiftFormat (4 files). Every package built with its tests without warnings (Bytes, BytesCompression, Disk,
  NativeZipArchive, NativeAEA, Native7z, NativeMacEncodings, NativeArchives, BinaryParsingComparison, MQTT, HTTPBytes)
  and the app (unsigned: the signing certificate is missing; `build.sh` exits 1 at its last step for unsigned builds).
  Fast suites: Bytes 473, BytesCompression 487, NativeZip 81, NativeAEA 121 (five time limits ran out once with three
  other suites running; alone, all pass in 40 s), Native7z 47, NativeMacEncodings 32, NativeArchives 29,
  BinaryParsingComparison 17, MQTT 20, HTTPBytes 269, Disk 148.
- **Open, not from this step**: Disk's `aResourceForkDecompressesAndIsCountedSo` (review 3, this morning) failed once
  in two full runs (`forkFiles` and `inlineFiles` not 0 while `plainFiles` was 2) and passes alone: a file counted
  plain without its compressed count going down, or the wrong one going down, some of the time. Not reproduced or
  traced here.

An adversarial review of the macro plugin and Bytes' new API after phase 6 (new public API and generated code every
format reads through), in parallel with that phase's testing.
