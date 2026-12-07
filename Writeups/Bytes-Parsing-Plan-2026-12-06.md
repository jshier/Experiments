# Bytes parsing: bugs, new API, macro gaps, cleanups, adoption (plan, 2026-12-06)

The request, after the four-way review of Bytes and its clients (reported in the session, 2026-12-06): fix the five
bugs; implement each new API and adopt it where needed; fill the macro gaps; perform the cleanups; adopt Bytes API and
its byte types (`Byte`, `ByteN`, bit fields, enums read `as:` a group) wherever non-integer values (flags, tags, magic
numbers, kinds) are parsed as `Int`/`UIntN` and masked by hand. Everything builds without warnings; benchmarks only
for the new features and the performance changes.

## The plan's review, and what changed (2026-12-06)

A read-only reviewer checked the plan with probes (`~/Scratch/bytes-parsing.noindex/plan-review/`). Confirmed: the
protocol with `RawSpan`/`MutableRawSpan` requirements, `.leb128(…)` static-member lookup, `ifComplete` with a
copyable result, `readSectionIfComplete` returning `Self?`, and `InlineArray` built in an expansion all compile on
Swift 6.4.4; bug 1 is real (`feffffff` against `fffffffe`). Changes it caused, which supersede the sections below:

1. **Phase B runs in layers, not all at once.** Every dependency is a path, and they chain (BytesCrypto →
   BytesCompression → Disk → archives; HTTPBytes and SocketStream on BytesCompression; NativeAEA and NativeZip on
   Disk's AppleDouble and `ExtendedAttributeBlob`). Layer 1: B5 (BytesCrypto) and MQTT (Bytes only). Layer 2: B1
   (BytesCompression). Layer 3: B3 (Disk, NativeMacEncodings) and B4 (HTTPBytes, SocketStream). Layer 4: B2 (archives,
   NativeArchives) and Nunarchiver's `mise run build`. A layer starts when the one below it builds and passes.
2. **Phase A leaves every package building.** I move every caller of the API it renames or removes (LEB128 overloads:
   BytesCompression's `XZFormat`, MQTT, BinaryParsingComparison's `MQTTPublish`; the view rename: NativeMacEncodings'
   `SixBit`, README, DocC) and build every package, CryptoComparison, SocketStream on its pinned toolchain (attribute
   changes, swiftlang/swift#90225), and Nunarchiver, before phase B starts.
3. **Macro fields of unknown types** already go through `read(T.self, as: G.self)`; the gap is signedness and
   `Byte`. A new `read(_:asField:_:)` family (integer and `RawRepresentable` overloads; integers sign-extended when
   `I.isSigned && I != Int`, the rule spelled types follow) is emitted for every type the plugin doesn't recognize,
   plus an integer `as: Byte.self` overload. No `signed:` argument.
4. **`ifComplete` is for reads on the stream's own cursor only** (a section's end also throws `insufficientData`, so
   a malformed frame's sections would read as "wait"); documented, and its adopters use it for headers only, then
   `readSectionIfComplete(byteCount:)`.
5. **Prefix-reserving writes:** the existing `write(sectionPrefixedBy: LEB128…) { }` generalizes to encodings (its
   move becomes one `memmove`, not a byte loop). MQTT's `writeMQTTPacket` keeps writing its known length (no
   adoption). DERWriter computes lengths first where it can, else reserves and moves.
6. **`bytes(since:)` is documented** as taking a position from the same cursor (sections restart at 0, which a
   precondition can't detect); X.509 takes its TBS position inside the section that holds it.
7. **Checksum adoptions narrowed:** `expectChecksum` for XZ's index and block headers, MacBinary/BinHex CRC16; tar
   (its field counts as spaces, signed or unsigned sums), gzip's FHCRC (low 16 bits of CRC-32), and 7z's start header
   (the CRC precedes its bytes) use `bytes(since:)` and their own compare.
8. **`skip(toMultipleOf:relativeTo:)`** takes an origin (a stream offset's complement for cpio newc, which aligns to
   stream offsets); adopter: CpioWalker, and the comparison's PCAPNG port.
9. **Zip DOS dates:** benchmark a fixture without extended timestamps first; if `Calendar` costs enough to matter, a
   fast path for in-range fields away from DST transitions (days-from-civil plus the offset, checked by a second
   lookup) and `Calendar` for everything else, with a differential test against `Calendar` over the edge cases
   (0x0000, month 15, Feb 31, hour 31, DST gap and overlap). Else leave it.
10. **BytesMacros dependencies:** Disk, NativeMacEncodings, Native7z gain BytesMacros for their records (everything
    downstream of them, Nunarchiver included, already builds swift-syntax through NativeZip/NativeAEA). BytesCompression,
    HTTPBytes, MQTT don't: hand-written parsing with Bytes API, literal `ASCIISet` tables.
11. **`validate()`** is always called by the generated code; a no-op default in an extension of `FixedSizeBinary`
    (which both macros conform to) is shadowed by the type's own method wherever it's declared, so a `validate()` in
    an extension isn't skipped.
12. **LEB128 behind the protocol:** `decode` is `@inline(__always)` with the one-byte path inline and the rest out of
    line; checked that it inlines and `maxByteCount` folds (`Tools/calls`, not only for witness calls).
13. **TLS carry:** capped at 2^18 bytes (a local limit, documented; the largest legal NewSessionTicket is about 131
    KB); a pending carry also rejects ChangeCipherSpec and `.finish` (`decodeError`).
14. `expectIfComplete` throws `.mismatch`, as `expect` does. `asciiOctalField` accepts full-width digits, with a
    differential test against TarWalker's `number`. Clients catching `insufficientData` on the A1.5 paths are checked
    (8 catch sites).
15. **Dropped as unneeded or without an adopter:** `PrefixedLength` (the ByteGroup overloads cover it), the `UInt64`
    `@Magic` (`@Magic(bytes:)` already takes PNG's), `readIfPresent`. Signed bulk reads are for groups narrower than
    the type (a full-width signed read is a bit-pattern cast of the unsigned one). Kept with named adopters: the mode
    conversion (the ELF and PCAPNG ports), `Float`/`Double` reads (the macros' float fields, BPList's reals).
16. `located(_:in:)` handles an empty span (no base address) by returning the cursor's own offset, and its doc says
    an atomic section read rewinds to the section's start.

## Order and who does what

Bytes is everyone's dependency, so it changes first and alone (phase A, me). Then the clients change in parallel,
each agent with its own packages and Bytes read-only (phase B); an agent that needs Bytes API it lacks prototypes it
locally and reports it, and I add it after. Phase C is benchmarks and write-ups.

| Phase | Who | Packages edited |
|---|---|---|
| A | me | `Bytes` (Bytes, BytesMacros, BytesMacrosPlugin, docs, tests) |
| B1 | agent | `BytesCompression` |
| B2 | agent | `NativeZipArchive`, `NativeAEA`, `Native7z`, `NativeArchives` |
| B3 | agent | `Disk`, `NativeMacEncodings` |
| B4 | agent | `HTTPBytes` (and its `Benchmarks` package), `MQTT`, `SocketStream` |
| B5 | agent | `Bytes/Sources/BytesCrypto` and its tests only (Bytes core frozen by then) |
| C | me | benchmarks, `RESULTS.md`s, `LESSONS.md`, `COMPARISON.md` where rows move |

"Before" baselines (`pr-1206-before`) were saved before any edit for MQTT, Native7z, NativeZip's directory rows, and
HTTPBytes' parsing rows; Bytes' and the comparison's current numbers are `bpc-1206-after2` and `bpc-1206-final*`.

## Phase A: Bytes

### A1. The five bugs

1. **Byte order of `read(_:count:)` on byte-ordered cursors.** Rename the zero-copy view
   `read<T: ConvertibleFromBytes>(_:count:) -> Span<T>` to `read(viewing:count:)` (its callers move), so `count:`
   always means decoded values. Add, on `Mode: ByteOrderedCursorMode`, `read<I: FixedWidthInteger &
   ConvertibleFromBytes>(_:count:) -> [I]` and `read(_:into: inout OutputSpan<I>)`, forwarding to the existing
   per-order bulk loops (`read(_:_:count:)`); signed types through the new signed bulk read (A3). A test that a
   big-endian reader's `read(UInt32.self, count:)` is big-endian.
2. **Validation inside the atomic region.** `@BinaryRecord` and `@BitFields` call `try self.validate()` after the
   fields, inside the generated `do`/`catch` (so a failing check rewinds), when the type declares a `validate()`
   method (seen by the macro in the declaration's members). `@BitFields` gains `@Field(bits:expecting:)` and
   `@Flag(bit:expecting:)`. `WritingParsers.md`'s example moves its version check into `validate()`, and the text
   says why.
3. **SocketStream:** `PacketChecker` passes `maximumPacketSize: receiveCapacity` (an oversized packet is then an
   error, not a trap or a spin). A test with a packet larger than the receive buffer.
4. **TLS handshake messages across records** (RFC 8446 §5.1): `TLSRecordOpener` keeps a partial post-handshake
   message in a carry (allocated only when a message is split; capped at 2^16 + 4 bytes, `decodeError` beyond), joins
   the next handshake record to it, and rejects a carry pending at a key change or when a non-handshake record
   arrives (`unexpectedMessage`). Tests: a NewSessionTicket split at every byte across two records, a KeyUpdate split
   (allowed, must end its record), a split message followed by application data (rejected). Done by B5.
5. **Huge offsets and counts:** `init(_:atByteOffset:)`, `read(byteCount:)`, `skip(byteCount:)` (via `_byteCount`)
   throw `.invalidValue` for a value beyond `Int`, as `seek` does. `BinaryParsable`'s doc requires that a throwing
   parse consume nothing, and `read(_: T.Type)` for `BinaryParsable` rewinds on a throw (catch path only), so
   hand-written conformances get the contract too.

### A2. New API

1. **Integer encodings.** A protocol for variable-length (and fixed) unsigned integers, used as a value:

   ```swift
   public protocol IntegerEncoding: Sendable {
       /// The longest encoding, in bytes.
       var maximumByteCount: Int { get }
       /// The integer at `offset` (in bounds or at the end) and its length. Throws insufficientData if the data ends
       /// inside it, invalidValue if it breaks the encoding's rules (too long, not minimal when required, too large).
       func decode(_ bytes: RawSpan, at offset: Int) throws(BytesError) -> (value: UInt64, byteCount: Int)
       func byteCount(of value: UInt64) -> Int          // 0 if the value can't be encoded
       func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int)
   }
   ```

   Conformers in Bytes: `LEB128` (becomes a struct: `.leb128(maxByteCount:requiringMinimal:)`), `QUICVarint`
   (`.quic`, RFC 9000 §16, moved from HTTPBytes, unchecked loads after one guard), and `PrefixedLength<L: ByteGroup>`
   (`.bytes(Byte2.self, .bigEndian)`) so a fixed-width length can be passed where an encoding is expected. BytesCrypto
   adds `DERLength` (definite, minimal, at most 4 length bytes). Reader and writer API taking any encoding, replacing
   the six LEB128-only overloads (callers move to `.leb128(…)`): `read(_ encoding:) -> UInt64`,
   `read(sectionPrefixedBy:)`, `read(bytesPrefixedBy:)`, `read(utf8PrefixedBy:)`, `readSectionIfComplete(prefixedBy:)`,
   `write(_:as:)`, `write(_:prefixedBy:)`, `write(prefixedBy:body)` (reserve `maximumByteCount`, move the body back by
   the unused prefix bytes: serves MQTT's remaining length and DER). The ByteGroup-with-order overloads stay (they are
   the common, tuned spelling). Plus a closure form, `read(sectionPrefixedBy:) { section in … }`, that calls
   `expectEnd()` after the body and is atomic. Each method is `@inline(__always)`, the protocol requirement calls
   are on a concrete conformer after specialization: checked with `Tools/calls` that MQTT's and zip's paths have no
   witness calls.
   - **LEB128 speed:** when 8 bytes remain, one `UInt64` load, the end from `trailingZeroBitCount` of the inverted
     continuation bits, and the 7-bit groups compacted with three mask/shift/or steps; `maxByteCount`, minimal, and the
     10th-byte rule checked on the word; the byte loop stays for the last 7 bytes of a span and 9–10-byte values.
   - **Adoption:** MQTT's VBI, HTTP/3's varints (frames, SETTINGS, QPACK's encoder stream where whole), HPACK's and
     QPACK's prefix-integer continuations (`LEB128(maxByteCount: 5/9).decode(_:at:)`, then the mask and the limit),
     DER/X.509/RSA/EC parsing (`readASN1(.sequence) -> Self` on `DERLength`), BytesCompression's varints if any.
2. **Absolute error offsets:** `located(_:in root: RawSpan) -> LocatedBytesError`, the offset by pointer
   difference from `root`'s start (catch path only; precondition that the cursor's span is inside `root`). Adopted by
   X.509's `init(parsing:)`, 7z's header errors, Apple Archive's header errors, zip's entry errors where their error
   types can carry an offset (no new error cases where none fit).
3. **Checksummed regions:** `bytes(since: Position) -> RawSpan` (byte-aligned, `since` at or before the cursor), and
   `expectChecksum(_: C.Type, since:, equals:)` for any `RunningChecksum`, throwing `.checksumMismatch`. Adopted by
   gzip's header CRC, XZ's index and block-header CRCs, 7z's start header, MacBinary/BinHex CRC16 (after
   NativeMacEncodings' CRC16 becomes a `RunningChecksum`), tar's checksum, X.509's TBS bytes.
4. **Scans:** `RawSpan.firstByteOffset(where:from:)` (16 lanes at a time from any start), and
   `RawSpan.firstByteOffset(of needle: RawSpan, from:)` (first/last-byte candidates, `Load.candidates`, then a compare).
   Adopted at HTTPBytes' `extracting(droppingFirst:)…map { s + $0 }` sites, XAR's `skip(past:)`, BinHex's banner, tar's
   raw attribute search.
5. **Incremental parsing:** `ifComplete(_ body:) throws(BytesError) -> R?` (atomic; `nil` and nothing consumed on
   `insufficientData`, rethrows anything else) and `readSectionIfComplete(byteCount:) -> Self?`. Adopted by MQTT's
   framing, HTTP/2 and HTTP/3 frame parsers, the TLS record opener, and the XZ, gzip, bzip2 stage machines where they
   hand-write `catch .insufficientData`. (No enum carrying a section: `~Escapable` payloads in a custom enum aren't
   worth the lifetime annotations; "needs at least n more" is the caller's `n - remainingByteCount`.)
6. **Magic numbers:** `@BinaryRecord` generates `static func hasMagic(_: RawSpan) -> Bool` when its first field is a
   `@Magic`; `@Magic(_:_:)` takes a `UInt64` (PNG's 8-byte signature); `@Magic(_ group:, oneOf: UInt64...)` for
   numeric alternatives; `expectIfComplete(_ magic: T, mask: T?) -> Bool` on readers (throws `.invalidValue` on a
   mismatch within the bytes present, `false` if the data ends first, consumes on a match).
7. **Strings:** `maxByteCount:` on `read(bytesTerminatedBy:)`/`read(utf8TerminatedBy:)` (scans at most that many
   bytes plus one; `.invalidValue` past it, which more data can't fix); `read(bytesPaddedTo:padding:)` (consumes the
   width, returns the part before the first padding byte) and `read(utf8PaddedTo:padding:)`;
   `read(_:asciiOctalField:)` (tar's: leading spaces, digits, a NUL or space terminator, all-padding is 0);
   `read(utf16TerminatedBy:_:) -> String` (aligned zero `Byte2` scan, non-generic transcoding with an ASCII fast
   path). `read(utf8TerminatedBy:)` scans once for terminator-or-non-ASCII (valid without a second pass when the
   terminator comes first).
8. **Records whose length includes its prefix:** `forEachRecord(prefixedBy: L.self, order, includingPrefix:)` (no
   tag). Adopted by Disk's metadata walks, AEA, TarWalker (through Disk's `ExtendedAttributeBlob`, which gains
   `forEach { name, value in }` and `contains(name:)`).
9. **ASCII:** `read(_:asciiHexDigitsUpTo:)`; `FixedWidthInteger.init(asciiDigits: RawSpan) throws(BytesError)` (the
   internal `_ASCIIDigits.value(of:)` made public); `ASCIISet` (columns table: bit `h` of `columns[l]` set when byte
   `h << 4 | l` is a member; two lookups, an AND, a compare per 16 lanes; `contains(_:)` for one byte) with
   `ByteLanes.matching(_ set:)`, an `init(members:)` for tests and cold code, and a `#asciiSet("…")` expression macro
   in BytesMacros that expands to the literal table. HTTPBytes and MQTT don't depend on BytesMacros (swift-syntax):
   they write the literal table, checked by a test against `init(members:)`.
10. **Small helpers:** `skip(toMultipleOf:)` (relative to the cursor's span start; document it), `readIfPresent(_:)`
    (`nil` at the end, throws on a partial value), `RawSpan.read(_ group:, _ order:, at:) throws(BytesError)` (and the
    byte-ordered cursor-free form is the same with an order), a non-throwing conversion between byte-aligned modes
    (`init<M: ByteAlignedCursorMode>(_ reader: consuming GenericBytesReader<M>)`, keeping the offset), `Float`/`Double`
    reads and writes (byte-ordered `read(Double.self)`, aligned `read(Float.self, as: Byte4.self, order)`).
11. **`BitBuffer`:** `alignToByteRequiringZeros() -> Bool` and `valueError` (`isOverrun ? .insufficientData :
    .invalidValue`).

### A3. Bytes performance

1. LEB128 word path (A2.1).
2. `QUICVarint` with one guard and unchecked loads (A2.1).
3. `readArray(of: T.self, count:)` for `T: BinaryParsable & FixedSizeBinary` (and the `ByteOrderedParsable` form):
   the byte count from `T.byteCount`, `T(parsing:)` (which the macros make `@inline(always)`) on both paths, no closure
   or annotation. The ELF port moves to it if it's at least as fast as its hand loops.
4. Signed bulk reads: `read(Int32.self, asSigned: Byte3.self, order, count:)` and `into:` (sign extension in the
   per-order loops, checked `vector128` with `Tools/loops`); `Float`/`Double` bulk reads by bit pattern. The guide's
   24-bit example uses it; the comparison's 24-bit row gets a bulk variant.
5. `read(utf8TerminatedBy:)` in one pass (A2.7).

### A4. Macro gaps

- `Float`/`Double` fields (`@Field(Byte4.self) var x: Float`), through the A2.10 reads.
- Field types the plugin doesn't know (type aliases): emit `read(T.self, as: group)` and let overload resolution pick
  integer or `RawRepresentable`; spelled signed types keep `asSigned:`; `@Field(_:signed: true)` for an alias of a
  signed type narrower than its group (documented).
- Fixed-count arrays: `@Field(Byte4.self, count: 16) var directories: InlineArray<16, UInt32>` (and of nested
  records: `@Field(count: 4) var partitions: InlineArray<4, Partition>`).
- Per-field byte order: `@Field(Byte4.self, .bigEndian)` in any record.
- `@BitFields`: `expecting:` (A1.2), overlapping fields and fields over reserved ranges are compile-time errors.
- `validate()` (A1.2), `hasMagic` (A2.6), numeric `@Magic` (A2.6), `#asciiSet` (A2.9).

Each with an expansion snapshot (`record: .failed` to record) and a usage test.

## Phase B: clients (agents; Bytes read-only)

Each agent: read AGENTS.md and the plan; adopt the phase-A API listed for its packages; do its cleanups; sweep its
packages for item 5 (flags read as `UInt8` and masked → `Byte` with `BitFlag`/`BitField` or a `@BitFields` type; tags
and kinds compared as integers → enums read `as:` a group; magic numbers loaded and compared → `@Magic`/`expect`;
fixed headers read field by field with raw loads → `@BinaryRecord`); build with no warnings; run its packages' tests;
format the files it changed; report what changed, what it didn't and why, and any Bytes API it wanted.

- **B1 BytesCompression:** one Apple block-header parser (`bvx*`/`bv4`, LZFSE v2 fields as `BitField` constants) for
  the four copies; one LZMA2 chunk-header parser and `LZMAProperties(lzma2Byte:dictionarySize:)`; one XZ index-record
  reader; a shared gzip fixed header; `GzipHeader.parse` with `expect` and `read(bytesTerminatedBy:)`, no array per
  parse; `XZCursor` → `LittleEndianBytesReader` and an extension; Zstd onto `InputCarry` (with `withUnit` taking a
  `RawSpan` and a size-remembering `consume()`) and a paragraph on the three split-input strategies; cold bit reads
  onto `BitBuffer` (LZFSE frequencies, Zstd's NCount and `ZstdFSE.peek`, Brotli's nibbles and metadata bytes); Brotli's
  padding through `alignToByteRequiringZeros`; bzip2/Brotli/Deflate through `valueError`; `bytes(since:)` and
  `ifComplete` where they hand-write it; `expectIfComplete` for the magic checks. Hot loops untouched (Deflate
  `FastBits`, the reverse bit readers, the range decoder: the review's "leave as is").
- **B2 archives:** delete NativeZip's `ByteReader` control (files, the two public functions,
  `date(dosDate:dosTime:)` if only they use it, the two benchmark rows); zip DOS dates without `Calendar` (a UTC
  computation plus the local offset, `TimeZone.current` read once per parse; same results as now, tested across
  DST); `readSizedID` and AEA's subtype loop through `read(_:byteCount:_:)`; 7z's `number()` as one count plus one
  `read(UInt64.self, byteCount:)`, inlined into its callers; 7z's signature header as a `@BinaryRecord` with
  `expectChecksum`; 7z names through `read(utf16TerminatedBy:)` without the `[UInt16]`; 7z/AA01/AppleDouble magic
  through `hasMagic` (and `NativeArchives/ArchiveFormat` using it); tar headers as a record (fixed-width fields,
  `asciiOctalField`, base-256 cold path), tar's checksum through `bytes(since:)`; XAR's `XMLScanner` on spans with
  the substring search, no array per tag, `unescape` only when there's an `&`; AEA's prologue decoded once; the
  three walkers' header-across-chunks logic shared if it really is the same (report if not); `located(in:)` in error
  paths that can carry an offset.
- **B3 Disk, NativeMacEncodings:** AppleDouble/AppleSingle as `@BinaryRecord(.bigEndian)` types in Disk, taking a
  `RawSpan`, used by both (`hasMagic` for detection); `ExtendedAttributeBlob` reading API and the metadata walks on
  `forEachRecord(prefixedBy:includingPrefix:)`; MacBinary, FinderInfo, `CompressedFile` headers as records
  (`Reserved`/`expecting: 0` for the zero bytes); CRC16 as a `RunningChecksum` with `expectChecksum`; BinHex banner
  through the substring search.
- **B4 HTTPBytes, MQTT, SocketStream:** QUIC varint from Bytes; HPACK/QPACK continuations through `LEB128.decode`;
  `firstByteOffset(where:from:)` at the ten sites and HeadScanner's `firstMatch` if it's no faster; the token class
  as one `ASCIISet` (HeadScanner's `isTokenCharacter`, ChunkedDecoder's `isTokenByte`, `nonToken`), the
  `matching` chains in `RequestTarget`/`StructuredFieldEncoder`/MQTT wildcards as sets where it's fewer operations;
  chunk sizes through `read(_:asciiHexDigitsUpTo:)` and the encoder through `write(_:asciiHexDigits:)`;
  `HTTPToken.decimal` through `init(asciiDigits:)`; MQTT, HTTP/2, HTTP/3 framing through `ifComplete` and
  `readSectionIfComplete(byteCount:)`; MQTT's VBI through `.leb128(maxByteCount: 4, requiringMinimal: true)` and
  `writeMQTTPacket` through `write(prefixedBy:)` if it measures no worse; SocketStream's packet limit (A1.3).
- **B5 BytesCrypto:** `DERLength`, `readASN1(_ tag:) -> Self` and the closure form (ending the 26 `expectASN1End`
  pairs and the 18 wrappers); X.509's TLV iterator and its 7 offset-keeping readers through `bytes(since:)`;
  `located(in:)` in X.509; `DERWriter` through `append(copying:)` and `write(prefixedBy:)` with `DERLength` (no array
  per nesting level); the TLS handshake carry (A1.4); TLS record framing through `ifComplete`. The portable builds'
  suites too.

## Phase C: measure and record

Benchmarks (one run each, instruction counts as the claim; times only within one run):

- Bytes `BytesBenchmarks`: the existing LEB128 rows, plus new rows for QUIC varints, `readArray(of:)`, signed 24-bit
  bulk reads, terminated UTF-8 names, `firstByteOffset(of: RawSpan)`. Against `bpc-1206-after2`.
- `ComparisonBenchmarks`: the 24-bit row (bulk variant), ELF (if it moves to `readArray(of:)`), against
  `bpc-1206-final`.
- Clients against `pr-1206-before`: MQTT, Native7z, NativeZip's directory rows (DOS dates: a Windows-style fixture
  if the current one has extended timestamps), HTTPBytes' HPACK/QPACK/HTTP1/structured-field rows.
- Codegen checks: `Tools/loops --require vector128` on the signed bulk loop; `Tools/calls` on MQTT's and zip's parse
  paths for witness or `swift_allocObject` calls after the encoding refactor.

Record in `Bytes/Benchmarks/RESULTS.md`, each client's `RESULTS.md`, `BinaryParsingComparison/RESULTS.md` and
`COMPARISON.md` (and the published doc) if comparison rows move, and `LESSONS.md`.

## Risks

- **The encoding refactor touches tuned paths** (MQTT, zip). Mitigation: the ByteGroup overloads stay as they are;
  only LEB128 callers move; `Tools/calls` and MQTT's rows confirm.
- **`readArray(of:)` may still not inline** on both paths: measured against the hand loop before the ELF port moves.
- **Macro changes re-record snapshots**: every changed snapshot read before accepting.
- **Renaming `read(_:count:)`** (the view): on aligned cursors the old spelling stops compiling (no `count:`-only
  array overload there), so the compiler finds those callers; on byte-ordered cursors it would silently become the
  ordered array (indexing works on both), so the rename lands first, alone, every caller in every package moved to
  `read(viewing:count:)` and built, before the ordered overload is added.
- **Scope**: many packages; phase B agents report what they skipped rather than force a change that measures worse.

## Outcome (2026-12-06)

Done: phases A, B (every layer), and C. Every package builds with no new warnings (SocketStream's `-dyld_env` is
old) and its full suite passes, Nunarchiver's `mise run build` included. Numbers: `Bytes/Benchmarks/RESULTS.md` and
each client's RESULTS.md (`parsing-1206-after`); lessons: `LESSONS.md`, "The parsing plan's phase A…" and "…phase
B…".

- **Biggest wins**: Native7z's open (−52% instructions, mallocs 1,090 → 45 for 1,000 files), NativeZip's DOS times
  (4,500–6,500 → about 115 instructions a time, no benchmark row reaches it yet), the new reads against hand loops
  (signed samples 5.6×, needle search 5.4×, record tables 1.6× fewer instructions), HTTPBytes' heads (−2–3%, −8% for
  known names over top-1k), the IntegerEncoding protocol (LEB128 2.01 M → 1.42 M).
- **Skipped after measuring** (kept by hand): HPACK/QPACK prefix integers, HTTPBytes' scalar token map, two-member
  `matching` chains, `firstMatch` (untimed), `readArray(of:)` for ELF (would need a second array), the walkers'
  shared chunk logic (only 8 lines alike).
- **Costs accepted**: MQTT parse +1.2–1.8% and QUIC through Bytes 1.55× a hand loop (the conformer check), NativeZip's
  directory parse +2.7% (located errors), chunk sizes of 8 hex digits 197 → 334.
- **Behaviour changes**: some corrupt xz/LZFSE inputs now `invalidValue` (not `insufficientData`); gzip's truncated
  reserved-flag header `unsupported`; error messages carry offsets (zip, AA, 7z, tar); DOS dates Gregorian whatever
  the system calendar; `QUICVariableLengthInteger`, NativeZip's `ByteReader` API, `AppleDouble.magicBytes` removed;
  `AppleDouble.init` takes a `RawSpan`.
- **Bytes API the agents wanted, not added**: `ByteLanes.notMatching(_ set:)`, `asciiHexDigitsUpTo` past 8 digits
  without a throwing second read, an inlined short path for `init(asciiDigits:)`, a cheaper 2–3-byte LEB128 path,
  `RawSpan.read(_:_:at:)`, a protocol for the generated `hasMagic`. Open question for the user:
  `X509Certificate.init(derEncoded:)` stays `BytesError`; the located form is `package init(locating:)`.
