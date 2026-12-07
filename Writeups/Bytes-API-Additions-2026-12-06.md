# Bytes API additions after the parsing plan (2026-12-06)

What the parsing plan's agents asked Bytes for (`Bytes-Parsing-Plan-2026-12-06.md`, "Outcome"), with the adopters
that asked, plus the benchmarks the plan left open. Access follows use: public where another package calls it
(AGENTS.md: there are no outside consumers, so reshape freely).

## The API

### 1. `ByteLanes.notMatching(_ set: ASCIISet) -> ByteMatches`

The lanes **not** in `set` (bytes 0x80 and above included): the same two lookups and AND as `matching(_:)`, ending in
`.== 0` instead of `.!= 0`, so no extra `mvn`. Adopter: HTTPBytes' `HTTPCharacters.outside(_:_:)` (its prototype,
used by `nonToken`, `nonURIByte`, `tokenStop`), deleted. Test: every byte in every lane against `!set.contains`.
Check: `Tools/loops` on `tokenEnd`'s vector loop, same instruction count as with `outside`.

### 2. `read(_:asciiHexDigitsUpTo:)` reads up to 16 digits in the fast path

Today the word path covers at most 8 digits, so HTTPBytes reads 8, then calls again for the rest (and the second call
throws when no digit follows: 197 → 334 instructions at 8 digits). New: with `maximumDigitCount > 8` and 16 bytes
remaining, two loads; count the first word's digits, and only if all 8 are digits, the second's (limited to
`maximumDigitCount - 8`); combine as `high << (4 × lowCount) | low`. `maximumDigitCount <= 8` keeps today's code
(the limit is usually a constant, so the branch folds). Fewer than 16 bytes left: the byte loop, as now. Adopter:
`ChunkedDecoder` reads `asciiHexDigitsUpTo: 16` once (its 16th-digit error stays: a 17th digit is left unread and
fails the line). Tests: every digit count 1–17 × either case × every remaining byte count around 8 and 16 (the
input ending inside the digits), against the byte loop; non-digits at every position.

### 3. `FixedWidthInteger.init(asciiDigits:)`: an inline path for 1–8 digits

Today every call goes out of line (`_ASCIIDigits.value(of:)`, a loop). New, inlined: for 1–8 digits, one word from
two overlapping loads (4–8 bytes: the first and last 4; 1–3: the first, middle, and last byte), shifted to the word's
top, checked and combined with the existing SWAR helpers (moved from `GenericBytesReader` to `_ASCIIDigits`, still
inlinable); 9 and more digits keep the out-of-line loops. Adopters: `HTTPToken.decimal` (Content-Length), NativeAEA's
and BinaryParsingComparison's callers found by grep. Tests: every length 1–20, a non-digit at every position, values
at each type's bounds, against the loop (kept as the reference in the test).

### 4. LEB128: a 2-byte path inside `decode`

`decode` inlines the 1-byte case and calls `_decodeLonger` for the rest. New: the second byte checked inline too
(`first >= 0x80`, a second byte present and below 0x80, `maxByteCount >= 2`, and if `requiringMinimal`, the second
byte nonzero) → `(first & 0x7F) | second << 7`, 2. Three bytes and more stay out of line. Measure the `LEB128: 1-4 B`
rows, MQTT's parse rows, and an HPACK/QPACK prefix-integer probe (prefix plus continuation: Bytes' decode at the
continuation's offset against HTTPBytes' loop at 1–4 continuation bytes). Keep only if LEB128's rows don't grow;
adopt in HPACK/QPACK only if the probe beats the hand loop at every length that occurs.

### 5. Positioned reads on `RawSpan`, without a cursor

For one value at a known offset (a magic, a record at a central directory's offset), today written as a reader made
at the offset and one read:

```swift
public extension RawSpan {
    func read<I: FixedWidthInteger & ConvertibleFromBytes>(_: I.Type, _ order: ByteOrder, at offset: some BinaryInteger) throws(BytesError) -> I
    func read<G: ByteGroup>(_: G.Type, _ order: ByteOrder, at offset: some BinaryInteger) throws(BytesError) -> G.Integer
    func read<T: BinaryParsable>(_: T.Type, at offset: some BinaryInteger) throws(BytesError) -> T          // fixed-order records
    func read<T: ByteOrderedParsable>(_: T.Type, _ order: ByteOrder, at offset: some BinaryInteger) throws(BytesError) -> T
}
```

The offset is any integer (zip's are `UInt64`): negative or past the end is `insufficientData` for "beyond the data"
(a negative one can't come from the data's own sizes; the precondition path costs the same compare). Records through
an `AlignedBytesReader`/byte-ordered reader made at the offset internally (one bounds check, the record's own).
Adopters: NativeZip's EOCD, ZIP64 locator and record, local header, and `bytes(of:from:)`; other one-shot readers
(`grep 'BytesReader(.*atByteOffset:'`, 10 sites) where it's shorter. Tests: every offset including negative,
`UInt64` past `Int.max`, end − size + 1.

### 6. `MagicNumbered`: a protocol for the generated `hasMagic`

```swift
public protocol MagicNumbered { static func hasMagic(_ bytes: RawSpan) -> Bool }
public extension MagicNumbered { static func hasMagic(_ bytes: RawSpan, at offset: some BinaryInteger) -> Bool }
```

`@BinaryRecord` adds the conformance (in its extension) whenever it generates `hasMagic`. The `at:` form is
NativeZip's `hasMagic(bytes(of:from:))` helper, generalized (false past the end). Adopters: NativeZip (its helper
deleted), the archives' public `hasMagic`s stay as forwarding statics (types that aren't records). Expansion snapshots
re-recorded.

### 7. `X509Certificate.init(locating:)` public

Its error carries the offset of the failing part (`LocatedBytesError`). Adopter: NativeAEA's `AEASignature`, where the
error says which certificate failed and at what offset, if `AEAError` has a case that can carry it; otherwise only
the access changes.

Not added: `@BinaryRecord` members narrower than `package` on `package` types (a witness must be as visible as the
conformance; a `package import Bytes` is the fix, documented in the macro's doc).

## Benchmarks

- **Bytes** (`ParsingAdditions.swift`, one run with old forms alongside): hex sizes of 1–16 digits in a
  chunk-size-like stream (`asciiHexDigitsUpTo: 16` against the 8-then-8 form); decimal fields of 1–19 digits
  (`init(asciiDigits:)` against `_ASCIIDigits.value(of:)`'s loop, through a non-inlined copy); LEB128 rows re-run;
  positioned reads (a record at each of 2,000 offsets: `read(_:at:)` against reader-at-offset).
- **NativeZip**: "Parse central directory (2,000 entries, DOS times only)" from the same files zipped with `zip -X`
  (no extra fields), so the DOS converter is measured; the existing row beside it.
- **HTTPBytes**: chunked bodies, field values, and heads re-run (the adopters of 1–3); `firstMatch` against Bytes'
  `firstMatch`-equivalent timed on an idle machine (a probe, alternated, minimum of rounds), kept or replaced by the
  result.
- **MQTT**: parse rows (LEB128's 2-byte path).

Every comparison by instructions; times only within one interleaved run. Results in each package's RESULTS.md and
LESSONS.md.

## Order

1. Bytes: items 1–7 with tests and DocC links checked; Bytes' full suite and the BytesCrypto portable suites.
2. Adopters (me; small): HTTPBytes (1, 2, 3, 4 if it wins), NativeZip (5, 6, benchmark row), NativeAEA (3, 5, 7),
   others from the greps; each package's suite.
3. Benchmarks and records; swiftformat on changed files; every package's build with no warnings.

## Review (adversarial, read-only agent; probes in `~/Scratch/api-plan-review-1206.noindex`)

Taken:

- **2**: the 16-byte gate sent maxima above 8 with 8–15 bytes left to the byte loop: now the first word needs 8
  bytes and only the second needs 16 (8 digits and fewer than 16 bytes: the loop from the start). HTTPBytes reads
  `asciiHexDigitsUpTo: 15`, not 16: a 16th digit is left unread and fails at the extensions' `;` check, with no
  guard of its own. The benchmark weights 1–4 digits.
- **3**: benchmarked against an inlined loop too, at 1–5, 6–8, and 9–18 digits; `@export(implementation)` (a
  protocol extension); a test with the digits inside more digits (a load outside the span would read them). The
  only adopter is HTTPBytes' `HTTPToken.decimal`, already calling it (NativeAEA's and the comparison's numbers are
  cursor reads).
- **4**: an exhaustive test (every byte pair at the end of a span, every `maxByteCount`, both minimal settings); a
  2-byte-only row (the 1–4 B mix dilutes it); one `UInt16` load (no change in counts); HPACK/QPACK dropped (their
  continuation is already out of line and rare).
- **5**: errors as `seek(toByteOffset:)`: negative or beyond `Int` is `invalidValue`, past the end
  `insufficientData`; the bounds check is `byteCount >= size && offset <= byteCount - size` (a single unsigned
  compare passes everything in a span shorter than the value); the integer-and-order overload dropped (readers take
  an order only through `ByteGroup`). Adopters: only the one-shot reads (NativeZip's ZIP64 locator and record,
  PCAPNG's magic, BPList's trailer; the EOCD and local header read on after the record). The benchmark replaced by a
  `Tools/calls` check that the offset folds for `Int` and `UInt64`.
- **6**: no protocol. One consumer (NativeZip, three static calls), and the macro's conformance lists, snapshots,
  and a witness for nothing; instead `RawSpan.bytes(from:)` (empty at, past, or before the span), which serves
  records' and other types' `hasMagic` alike.

Rejected: none outright. The MQTT row with packets of 128 B and more isn't added: the 2-byte LEB128 row measures the
path directly, and MQTT's rows stay the 1-byte path's regression check.

## Risks

- Overlapping loads read bytes twice: correct only because both loads are inside the span (lengths ≥ 4 for the
  4-byte pair); the 1–3 case must not load 4.
- The 16-digit path: a word of 8 digits followed by a non-digit in the second word's first byte must give 8 digits,
  and the second word's limit must not let a 17th digit in.
- `some BinaryInteger` offsets: a generic per call site; check it specializes and folds for `Int` (`Tools/calls`).
- LEB128's inline growth at every `read(.leb128())` site (MQTT's frame read): code size and the 1-byte path's
  instructions must not regress.

## Outcome

All seven items are in, with item 6 replaced as the review advised. Numbers are in `Bytes/Benchmarks/RESULTS.md`
and the clients' RESULTS.md; lessons are in `LESSONS.md` ("Bytes API additions…").

| Item | Result |
|---|---|
| 1. `notMatching` | In Bytes; HTTPBytes' `outside` deleted, its four callers moved |
| 2. Hex up to 16 digits | 20,000 chunk sizes: 1,787 K → 1,185 K instructions, 121 → 102 µs; HTTPBytes reads 15 digits once, chunked bodies −1.5 to −3.2% |
| 3. Inline `init(asciiDigits:)` | Faster than an inlined loop at 1–5 digits (39 against 58 µs, with 8% more instructions) and 6–8 (37 against 85); then (follow-up) 9–16 digits in two words: 48 against 140 µs, 9–18 row 180 → 91 µs; 17–19 keep the loop |
| 4. LEB128 2-byte path | 2-byte values 2,198 K → 722 K, mixed 1–4 B −25%; MQTT's 1-byte-only rows +0.4–1.1% (kept: break-even at about 5% 2-byte values) |
| 5. `RawSpan.read(_:_:at:)`, `read(_:at:)` | NativeZip's ZIP64 locator and record, PCAPNG's magic, BPList's trailer; the offset conversion folds for `Int` and `UInt64` |
| 6. `MagicNumbered` | Not added; `RawSpan.bytes(from:)` replaced NativeZip's helper |
| 7. `X509Certificate.init(locating:)` | Public; NativeAEA's error names the certificate and the offset |

The benchmarks are new rows in Bytes' `ASCII.swift` (chunk sizes, decimal fields in three length groups) and
`RunsAndCopies.swift` (LEB128 of 2 B), plus NativeZip's "DOS times only" row (4,325 K instructions against 4,407 K
with extended timestamps). HTTPBytes' `firstMatch` was compared against Bytes' `firstByteOffset(where:from:)` with
the same instructions on all 12 request-head rows, so it was removed. It was off the hot path: heads use
`targetScan`.

Every new test was checked by breaking the code it covers once:

- the 1–3-digit middle load (21 issues);
- the LEB128 minimal check (exhaustive pairs);
- the positioned read's end bound;
- the hex path's `secondCount == 0` select.
