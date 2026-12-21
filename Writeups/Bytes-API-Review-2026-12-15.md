# Bytes API review: reusable functionality (2026-12-15)

The user's request, 2026-12-15: review the Bytes API and its usage across the libraries for reusable functionality
(ergonomics, consistent parsing with named functions rather than operators, API on the `Bits` and `ByteN` types,
async functionality, and Swift Evolution proposals, merged and in flight, that will replace or should shape our own).
Five read-only reviewers (parsing, bits and byte primitives, async, Swift Evolution, client helpers) read the code;
nothing was built or measured. Their main claims were spot-checked against the code; corrected counts are given here.

The user approved: write this list, then do the mechanical replacements (group A), quick tests between iterations,
benchmarks at the end. Then group B ("plan and implement the Part B changes", with the date code entirely native:
Foundation's `Date` only in test and benchmark comparisons, or where a caller passes one in). Then the follow-ups and
recommendation 6, the wished-for API (2026-12-16). Groups C and D await approval; recommendations at the end of
"Progress".

**Overall:** the big primitives are already shared (`HuffmanTable`/`CanonicalCode`, `BitRegister`, `LZCopy`, inverse
BWT, MTF, `IntegerEncoding`, Disk's time conversions, `@BinaryRecord`). On operators: Bytes parses through named
members (`read`, `peek`, `expect`, `write(_:as:_:)`, `Byte4(ascii:)`); its operators are bit algebra on `Bits`,
`ByteGroup`, `ByteLanes`, `ByteMatches`. The operator-style parsing is in clients that assemble integers or write
constants by hand.

## Progress (2026-12-15)

Done (group A, fast tests passing per package; benchmarks still to run):

- A1 `rethrowing`: about 180 blocks converted (NativeAEA 51, NativeRar 29, NativeZipArchive 17, NativeStuffIt 10,
  NativeMacEncodings 9, MQTT 7, Native7z 5, NativeArchives 9, BytesCompression 8). Left as written, with reasons in
  comments where they recur: blocks whose catch cleans up, branches, records, or returns; results that are
  `~Escapable` (spans, readers, `EntryPath`, `X509Certificate`); `@inlinable` code under an `internal import Bytes`
  (NativeZip's `readContents`); the hot decode loops' transform blocks (ForkReader, the StuffIt X and LZMA2 decoders).
- A2 NativeStuffIt: headers on `@BinaryRecord` (classic, StuffIt 5, self-extractor, resource map, fork keys), local
  `BigEndian` deleted (65 sites), 11 hand bounds checks gone; the unar comparison passes.
- A3 NativeRar: 61 flag tests on named `BitFlag`/`BitField` types citing the technote and unrar names.
- A4: `bitSwapped` and NativeStuffIt's `bitReversed` copy → Bytes' `bitReversed` (`rbit`); RAR's CP437 loops →
  `CodePage437.appendUTF8`; Brotli/Deflate/7z/AEA/RAR/StuffIt/MQTT/Base64 `read(Byte.self).rawValue` →
  what the value ends up as: `read(Byte.self)` kept as a `Byte` (tar's type letter), `read(UInt8.self)` for numbers
  (MQTT's property values, LZMA properties), `read(Int.self, as: Byte.self)` to widen (and `BitBuffer.read(Int.self,
  as: Crumb.self)`); HTTPBytes' 49 hex-constant
  writes, Base64's padding, DER's newline, MQTT's `$share/` → `ByteN(ascii:)`.
- A5: Disk's `PostPasses.inLanes` and NativeAEA's `authenticate` on `forEachClaimed`.

Benchmarks, old (`HEAD`) against new, built side by side (M3 Ultra, Xcode's Swift 6.4.4; the machine was loaded by
other work, so instructions and mallocs are what count):

| Rows | Instructions | Mallocs |
|---|---|---|
| MQTT, all 24 (parse and encode PUBLISH, mixed streams, 1 and 32 cores) | ±0.1% | unchanged (0 where 0) |
| HTTPBytes HTTP/1 heads (34 rows), structured fields (3) | unchanged | unchanged |
| HTTPBytes chunked body, 4 KB chunks | −1.6% | 0 |
| BytesCompression Deflate, 1,000 × 64 B streams (`bitReversed` in code building) | −1.8% | unchanged |
| BytesCompression Brotli q5, parallel deflate (8 rows) | ±0.2% | unchanged |
| NativeZip parse central directory (2,000 entries) | −0.9% | unchanged |
| NativeZip extract 2,000 small files (Disk's post passes on `forEachClaimed`) | within the noise (3.0–4.6 G either way, two interleaved rounds) | 748 → 740 (p50, every round) |
| NativeZip verify 2,000 small files (parallel) | unchanged | unchanged |

New Bytes API (the user's go-ahead for generic API that removes `rawValue`s):

- `read(_:as: Byte.Type)` / `write(_:as: Byte.Type)` for integers on every cursor (byte readers had only `asField:`).
- `OutputRawSpan.append(_: some ByteGroup)`: the standard library's `append(_:as:)` is unsafe for groups (not
  `ConvertibleToBytes`; 3-, 5–7-byte groups are stored wider).
- `String(validUTF8PrefixOf:)`, moved from NativeRar.
- ASCII literals as bytes: `Byte` as a one-character literal (`"/"`), `ByteGroup` as a string literal (`case
  "IHDR":`), and `write(_: StaticString)`/`expect(_: StaticString)` for any length (`write("\r\n")`); identical
  release code to `ByteN(ascii:)`. `Bits`' binary-digit string literal is gone (`0b1010` instead). About 100 sites
  converted (HTTPBytes' writers, NativeAEA's tar types and keys, Base64, PEM, XAR dates); left: ternaries of two
  literals and `OutputRawSpan.append` (no literal overload), `hasPrefix`/`hasSuffix` (generic over the group).

Deferred, needing API not yet approved:

- BytesCrypto's three shift loops (DER lengths, small `INTEGER`s, RSA exponents): a reader costs more than a 1–8-byte
  loop in tuned code; a positioned variable-width load on `RawSpan` (with B7) is the clean replacement.
- Disk's Decmpfs header and map as `@BinaryRecord`s: gaps of 240 and 24 bytes need ~15 `Padding<Byte16>` fields;
  wait for a byte-count `Padding`.

Done (group B, 2026-12-15; design and decisions in "B in detail" below). Bytes done first, then
four agents in two waves (BytesCompression and HTTPBytes; then 7z/RAR/StuffIt and ZIP/AEA/MacEncodings/Archives),
Disk by hand; an adversarial review of the new core afterwards. Per item (numbers are the sections below):

- **B6 rotates**: `rotatedLeft/Right(by: Int)` for unsigned integers only (a signed `&>>` copies the sign bit in);
  copies deleted in SHA, Scrypt, ChaCha20, AES bitsliced, BLAKE2 (its protocol witness calls Bytes'), XXH32/64,
  BZip2's combined CRC ×3, HTTPBytes' field hashes ×3, NativeRar's legacy ciphers and `DataReader`, NativeStuffIt.
  `Tools/loops --require ror` passes on XXH32/64.
- **B7 `RawSpan.byte(at:)`**: one unsigned compare, the load's own check folds into it. About 400 sites, chosen by
  receiver type (Bytes ~40, BytesCompression 34, HTTPBytes 174 including `FieldGrammar.byte` (99 callers) and HTTPDate's
  wrapper, Disk 17, NativeRar 34, NativeAEA 28 plus its `XAR.byte` wrapper, NativeMacEncodings 14, Native7z 8,
  NativeZip 3). Left: unchecked pointer loads, `MutableRawSpan`s, and the one-byte rungs of 8/4/1-byte ladders.
  BytesCrypto's `byteOffsetLoad` is gone.
- **B8 waiting**: `KeyedWaiter`, `WaiterQueue.resumeAll`/`drain`, `wait(in:until:park:)`. Adopted by Native7z
  `Segments` and NativeRar `Streams` (its probe counts first checks via `isRecheck`); 14 hand wake loops gone (BytesAsync
  5, Disk 4, 7z 2, RAR 3, StuffIt 1); Disk's `JobStates` and large-file turn waiters are `KeyedWaiter`s. Kept their own
  waits by decision: StuffIt's `SolidStreams`, `AsyncLatch`, Disk's `JobQueue`, `ParallelBlockDecoder`.
- **B9 `AsyncEvent`**: Disk's `Removal` (no allocation per wait now; its QoS boost stays) and NativeAEA's payload
  promise. NativeRar's latch stays inside its table's lock.
- **B10 Disk boilerplate**: `DiskFailing` (SevenZipError, RarError, StuffItError, ZipError, XARError,
  MacEncodingError; not AEAError, whose init maps more cases), `DiskError.sentence` (StuffIt and XAR now print
  sentences like the rest), `ExtractionSettings.scheduled(for:)` (7z, RAR, StuffIt, XAR, AEA, MacEncodings, ZIP's
  shared extraction; `Extraction.run` itself uses it), `ExtractionReport.entryFailures(count:_:)` (7z, RAR, StuffIt).
  Fixed on the way: StuffIt's and XAR's planning filters missed `.disk(.cancelled)`; RAR and StuffIt built sources
  with more writers than Disk starts.
- **B11 checksums**: `CombinableChecksum` holds `combine` (CRC32, Adler32); `CRC16ARC`, `CRC64`, `BZip2CRC` are
  `RunningChecksum`s; NativeMacEncodings' test-only `combine` is gone.
- **B12 dates, entirely native**:
  - Bytes: `Timestamp` (moved from Disk, with `now` and `init(windowsFileTime:)`), `UTCDateTime`'s civil helpers
    (`daysSince1970`, `civilDate`, `weekday`, `daysAndSecond`; HTTPDate's and DOSTimes' copies deleted),
    `TimeZoneRules`: TZif v1–v4 and POSIX `TZ` rules (RFC 8536's extensions), UTC→local and local→UTC resolved as
    `Calendar.date(from:)` does, a cacheable period around a local time, `init(fixedOffset:)`.
  - Disk: `TimeZoneRules.current` and `init?(identifier:)` choose exactly as Foundation's `TimeZone.current` and
    `TimeZone(identifier:)` do (the abbreviation table first for `TZ`, `GMT±hh:mm` offsets with Foundation's quirks,
    exact-case zone files, no `posixrules`), cached per process; `DOSTimeConverter` without `Calendar` (about 40
    instructions a time after the first, against 4,500–6,500 for `Calendar`), returning `Int64` (it never fails).
  - Clients: `ZipEntry.modificationTime: Timestamp` (non-optional: every entry has a DOS time), `ArchiveEntry`, AEA
    entry headers, XIP's creation time, `CertificateChain.verify(at: Timestamp)`, HTTPDate's `now`; nunzip lists
    with `TimeZoneRules.current` (always Gregorian now) and sets `-T` with `utimensat`.
  - Foundation's `Date`/`Calendar`/`TimeZone` remain only in tests and benchmarks (as the reference) and in
    NativeISO8601 (a comparison with Foundation's parser by design).
  - Tests against Foundation: every known zone 1900–2107 (bulk); DOS times in 15 zones around every offset change
    2008–2025, 2030–2045, 2100–2107, shuffled and random (fast), every zone hourly 1980–2107 (bulk, >1 M times);
    10,000+ identifiers (every zone file, case variants, every generated offset name); `TZ`/`TZFILE` under 30 values in
    a child process against `TimeZone.current`; periods against a brute force for odd rules; the ends of `Int64`.
    Each fix was broken once to see its test fail.
- **B13** `LZMAProperties.aloneHeaderSize`, `alone(_:)`, `init(sevenZipProperties:)`: NativeAEA's two hand parsers
  and its `LZMAAloneHeader` record deleted; Native7z's coder setup uses it.
- **B14**: `FirstFailure` (Disk's post passes, `StreamBlockSource`, `ParallelStreamSource`), `UnixMode` (7z, RAR, ZIP),
  `addingSaturating` (Disk ×5, XZ, LZ4, RAR, ZIP, HTTPBytes' Retry-After), `Interrupts.run` (nunzip and `unwrap`),
  `TabSeparated` in BytesTestSupport (15 test readers; `#` lines aren't skipped: a manifest's first field may be a
  name starting with one; NativeRar's `passwords.tsv` keeps its first-tab split).
- **Not done**: `withBackgroundWork` returning a value (rejected in planning: no caller needs one). Planned but not
  built: `AsyncBufferPool` (for `BlockBufferPool` and NativeMacEncodings' `PiecePool`) and `PascalBytes<N>`;
  both are in the recommendations.

The adversarial review of the new core found two real bugs and several smaller ones, all fixed except where noted:
`TimeZoneRules.current` chose differently from Foundation for `EST`-style abbreviations, `GMT+5` offsets, and wrongly
cased names (now matched item by item); `period(containingLocal: .max)` trapped (rules now computed within ±2⁶⁰ s);
`period` disagreed with `offset` for rules whose start and end swap order between years (now the running offset);
`UTCDateTime.secondsSince1970(year:…)` trapped where `daysSince1970` wrapped (both wrap now, exact range documented);
attribute slips (`KeyedWaiter.init`, `DiskFailing`'s extension) and `unsafe` comments. Rejected: a nanoseconds
precondition in `Timestamp.init` (formats build Timestamps from archive fields: a hostile one would trap); returning
the wait helper's recheck value (correct as is; its contract that `ready` doesn't consume is documented and kept by
both adopters).

Behaviour changes to know: an HTTP Retry-After pushed below `Int64.min` by a hand-built negative delay saturates to
`.min` (was `.max`); nunzip's listing is Gregorian even under another calendar setting; StuffIt's and XAR's disk errors
print as sentences; each `ZipEntry` is 8 bytes larger.

Verification so far: every package that depends on Bytes or Disk builds with `--build-tests` and no warnings (Bytes,
BytesCompression, Disk, HTTPBytes and its benchmarks, MQTT, Native7z, NativeRar, NativeStuffIt, NativeZipArchive,
NativeAEA, NativeMacEncodings, NativeArchives, BinaryParsingComparison, CryptoComparison, SocketStream on its
toolchain); every fast set passes (Bytes 384 + 203 + 140, BytesCompression 685, Disk 244, HTTPBytes 275 with its 4
known issues, MQTT 21, Native7z 55, NativeRar 102 with its 1 known issue, NativeStuffIt 40, NativeZip 92, NativeAEA
153, NativeMacEncodings 42, NativeArchives 48); BytesCrypto's portable builds pass (202 each); DocC links in Bytes and
BytesCrypto resolve (cross-module `BytesError` links aside); the release bulk sets pass (TimeZoneRules 12, Disk's
dates 11, HTTPBytes' H2O corpus 3 with its known issue, NativeZip 11, NativeArchives 4); Unwrap's `mise run build`
succeeds without warnings. Codegen gates (Bytes, BytesCompression, HTTPBytes) pass; benchmarks are under
"Measurements" below.

### Follow-ups done (2026-12-15, after B)

- **`AsyncBufferPool`** (BytesAsync): one `RawStorage` of `count × stride` (plus optional extra bytes) handed out by an
  `AsyncIndexPool`; range-checked `bytes(_:at:count:)` (safe by `RawStorage.bytes`'s convention), `@unsafe`
  `withMutableBytes`, `withOutputRawSpan`, `pointer`, `buffer`, `extraBytes`. Under `BlockBufferPool`,
  `ParallelStreamSource`'s slots, and NativeMacEncodings' `PiecePool` (its staging is the extra bytes).
  `AsyncSegmentBufferPool`'s waiters are now `KeyedWaiter<Int>` with `resumeAll`. Its adversarial review found no
  memory-safety defect. Fixed: test gaps (offsets never checked; the `offset <= stride` clause removable unseen), no
  accessor for the extra bytes, `pointer` checking only the start (`buffer(_:at:count:)` added and adopted), foreign
  indexes released unchecked, `BlockBufferPool.buffers`' attribute, docs. Rejected: making `bytes` `@unsafe` (one
  convention with `RawStorage` and `BlockBufferPool`, to change together if at all); detecting a double release (a
  bitset per pool, documented instead). Other async candidates checked and left: `_ByteBudgetState`'s and
  `AsyncQueue`'s waiters carry more than a key; Disk's `LargeFileTable` holds typed slots.
- **Recommendation 5**: `combineCRC32` deleted; `ExtractionSettings.scheduled(for:maximumWriters:)` caps writers
  before the width (AEA passes its pool's held buffers, NativeMacEncodings 4); `Timestamp(seconds:plusNanoseconds:)`
  normalizes and saturates (TarWalker's negative pax times, RAR 1.5's 100 ns remainders); `TimeZoneRules.current`
  follows system zone changes through `notify_check` (no system call; `resetCurrent()` for tests and callers);
  `codegen-gates.tsv` rows for `byte(at:)` loops (Bytes 3, HTTPBytes 4 in a new file; six of seven fail with
  `byte(at:)` `@inline(never)`); a mutation fuzz of both zone parsers (20,000 rounds fast, 1,000,000 bulk). Not done:
  NativeISO8601's `Timestamp` entry point (no client, and a Bytes dependency would change what that experiment
  compares).
- **Found on the way**: `ExternalTool`'s input writer killed whole test runs with `SIGPIPE` when a reference tool
  exited before reading all its input (BytesCompression's `damagedStreams(fixture: bzip2)` in a full run); fixed with
  `F_SETNOSIGPIPE` and a throwing write, with a test in Bytes.
- **`Tools/job stop NAME [--timeout S]`**, added when the benchmarks had to stop for the user: ends the job's command
  and everything it started, by process tree rather than process group (the compiler's children leave the group, so
  killing the group left them running), then the runner; prints the state it ended in. Checks in `Tools/tests/job.sh`.

### Measurements (instructions and mallocs)

Benchmarks of 83af8ee (before A), 50844e2 (after A), and the working tree (after B and the follow-ups), each built
from its own tree (`~/Scratch/partab-bench.noindex`; script and tables in its `results/`), every package's suite once
(Bytes by `--target BytesBenchmarks --target Base64Benchmarks`: `CryptoTiming` rejects the filter's arguments). The
machine was in use, so instructions and mallocs are what count. The archive packages:

| Row | before A | after A | after B | Change |
|---|---|---|---|---|
| NativeZip: Extract 2,000 small files, instructions | — | 5.14 G | 4.42 G | −14.0% |
| NativeZip: Parse central directory, DOS times only, instructions | — | 1.80 M | 1.65 M | −8.2% |
| NativeZip: same, mallocs | — | 5 | 3 | −2 |
| NativeZip: Parse central directory (with extended times), instructions | — | 1.80 M | 1.86 M | +3.2% |
| NativeRar: Open-S3 / -howfar / -MITgcm, mallocs | 22 / 18 / 18 | 22 / 18 / 18 | 14 / 14 / 14 | −8 / −4 / −4 |
| NativeRar: Extract-howfar-1thread, instructions; mallocs | 56 G; 213 | 56 G; 197 | 55 G; 197 | −1.8%; −16 |
| NativeStuffIt: Open-application / -icons, instructions | 290 K / 611 K | 288 K / 596 K | 278 K / 586 K | −4.1% each |
| NativeStuffIt: Open-solid, instructions | 3.15 M | 3.23 M | 3.22 M | +2.2% |
| NativeStuffIt: Extract rows, mallocs | 517 / 775 / 765 | 497 / 766 / 749 | 511 / 766 / 749 | −1 to −2% |
| NativeAEA: Parse headers cpio odc / newc, instructions | 1.05 M / 2.50 M | 1.03 M / 2.47 M | 1.03 M / 2.48 M | −2.3% / −0.8% |
| NativeAEA: Open and verify; XAR open, instructions | 1.37 M; 35 M | 1.37 M; 35 M | 1.35 M; 34 M | −1.6%; −2.9% |
| NativeAEA: CompressedFile rows, mallocs | 451 / 230 / 233 / 233 | 450 / 230 / 232 / 233 | 453 / 232 / 235 / 235 | +2 each |
| NativeMacEncodings: Extract rows, mallocs | 72–84 | 71–81 | 71–82 | ±1 |
| Native7z: every row | | | | within 0.3% |

Decoding and verifying rows (Verify-*, Extract-solid, CompressedFile instructions) are unchanged to three digits, as
expected: neither part touched a decoder's loop.

The libraries (before A only where Bytes changed in A); "after fixes" is the working tree after the regressions
below were fixed (2026-12-16), against the same baselines:

| Row | before A | after A | after B | after fixes | Change from before |
|---|---|---|---|---|---|
| Base64: Encode 64 B, instructions | 20 M | 23 M | 23 M | 20 M | 0 (A's +15% fixed) |
| Base64: Encode 1 KB, instructions | 3.89 M | 4.07 M | 4.07 M | 3.88 M | −0.3% (A's +4.6% fixed) |
| BytesCrypto: every row (AES-GCM, ChaCha20, hashes, P-256, RSA, X.509, TLS) | | | | | within 0.3% |
| HTTPBytes: Accept, weight of text/html | — | 5.39 M | 5.77 M | 4.76 M | −11.8% (B's +7.0% fixed) |
| HTTPBytes: Accept-Language, weight of en-US | — | 302 K | 329 K | 269 K | −10.9% (B's +8.9% fixed) |
| HTTPBytes: Host / Content-Type / ETag | — | 1.16 M / 1.37 M / 88 K | 1.02 M / 1.26 M / 83 K | same | −11.9% / −8.0% / −5.7% |
| HTTPBytes: Cookie / Accept-Encoding / Cache-Control | — | 1.16 M / 3.39 M / 2.05 M | 1.12 M / 3.30 M / 2.00 M | 1.10 M / same | −4.6% / −2.7% / −2.1% |
| HTTPBytes: Date, Last-Modified | — | 781 K | 800 K | 800 K | +2.4% |
| HTTPBytes: HPACK, QPACK, HTTP/1 heads, structured fields (25 rows) | | | | | unchanged |
| BytesCompression: every decoder row | | | | | within 0.3% |
| BytesCompression: Stream source, parallel 8 MiB, mallocs (bzip2 / xz / zstd) | — | 105 / 115 / 117 | 108 / 118 / 119 | 106 / 116 / 117 | +1 / +1 / 0 |
| BytesCompression: Stream source zstd 8 MiB parallel, instructions | — | 36 M | 37 M | 36 M | 0 |
| Disk: Small files, 2,000 × 1–8 KB, instructions | — | 2.35 G | 2.51 G | 2.55 G, 2.31 G | noise: two runs of one tree differ 10% (kernel work) |
| Disk: every other row; mallocs everywhere | | | | | within 2% |

The regressions found and fixed:

- **Base64's encoder** (+15% at 64 B, from A): A wrote its padding as `writer.write("==")`, which reaches
  `write(_: StaticString)`; the SIL inliner declined its `@inline(__always)` in that function, leaving a call and the
  literal unfolded. `@inline(always)` on `write(_: StaticString)`, and `Tools/calls` shows no call.
- **HTTPBytes' weights** (+7–9%, from B): B replaced HTTPBytes' own unchecked byte load with `byte(at:)`, whose checked
  load's own test didn't always fold into its precondition. `byte(at:)` now loads unchecked after the precondition
  (one unsigned compare either way); the rows are now 11% under A, and `codegen-gates` still passes.
- **The parallel stream sources' mallocs** (+2–3, from B): `AsyncBufferPool` was a class over a `RawStorage` and an
  `AsyncIndexPool` (one more object per pool); it's now a struct holding them, copies being the same pool. One
  malloc more than before B remains for bzip2 and xz, not yet explained (probably `AsyncSegmentBufferPool`'s keyed
  waiters).

Left as they are: ZIP's directory parse with extended times (+3.2%: the native `Timestamp` path costs more than the
DOS-only path saves there), StuffIt's Open-solid (+2.2%, from A), HTTPBytes' Date (+2.4%, B's native date code).

### Recommendation 6 done (2026-12-16): the wished-for API

New in Bytes:

- **`rethrowing(as:on:_:)` and `rethrowing(as:from:_:)`**: error mapping for `~Escapable` sources and results. `on:`
  takes the source `inout` (a reader whose section the body returns); `from:` takes it by value (a span); the body's
  result depends on the source (`@_lifetime(copy value)` on the closure, which 6.4 accepts). Adopted in NativeRar's
  headers and planning, Native7z's planning, NativeZip's central directory and entry paths, HTTP/2's padding. Left
  hand-written, with reasons: TarWalker's (one block assigns several results), XAR's and AEA's catches with side
  effects, Deflate's (matches error cases), AEAArchive's (a tuple result), and Native7z's header parser (its transform
  reads `self` while `on:` holds `&reader`: overlapping access).
- **`RawSpan.integer(at:byteCount:_:)`**: a 0–8-byte big- or little-endian field at an offset, one unaligned load
  (starting at the offset, or ending at its end when the span is shorter), a byte loop only for spans under 8 bytes.
  BytesCrypto's three shift loops use it (DER long-form lengths, small `INTEGER`s with sign extension, RSA exponents
  and limbs); `smallInteger` has no loop left.
- **`hasPrefix(_: StaticString)`, `isPrefix(of: StaticString)`, `isAllZeros`**: UTF-8 text of any length, 16 bytes at
  a time; StuffIt 5's 80-byte signature check is two calls.
- **`Padding<let count: Int>` and `Reserved<let count: Int>`** (value generics) replace the byte-group forms: one load
  or store up to 8 bytes (16 for reserved reads) from any bit position, a scan or fill beyond. Every user migrated
  (StuffIt's split name and unused fields merged: `Padding<31>`, `<32>`, `<80>`, `<18>`; AEA's `Padding<22>`), and
  Disk's Decmpfs resource-fork header and map became `@BinaryRecord`s (`Padding<240>`, `<24>`, `<8>`), byte-identical
  to the hand-written stores and with no calls left in their writers.

Its adversarial review found no memory-safety or lifetime defect (the compiler refused every escape the reviewer
tried through the new `rethrowing`s). Fixed from it:

- `hasPrefix("é")` trapped: a one-scalar literal is a `Byte` wherever a `Byte` overload exists, and a non-ASCII one
  fails `Byte`'s ASCII check. The same holds for `write("é")` and `expect("é")` since A. Kept (making `StaticString`
  win would send every ASCII literal through the slower path that cost Base64 15%); documented, with a clearer trap
  message and `hasPrefix("\u{FEFF}" as StaticString)` for UTF-8 prefixes (`write` and `expect` take ASCII only).
- `Padding`/`Reserved` over 8 bytes trapped off a byte boundary, where the byte-group forms worked: writes now fill 8
  bytes at a time there; reserved reads take 9–16 bytes in one load, and past 16 keep a documented precondition (the
  reader is `~Copyable`, so it can't read ahead from a copy).
- A negative count now traps in `byteCount` rather than shifting a record's size.
- Tests for each, and sub-span (unaligned base) sweeps for `integer(at:)` and `isAllZeros`.

Not changed: `try?` on Decmpfs's record writes hides no overflow (an `Int` field too large traps, as `UInt32(_:)` did,
and the fork is capped at `UInt32.max` before).

Also found: SwiftFormat 0.64.8 joins `Padding< -1>` into `Padding<-1>`, which doesn't parse (report in
`~/Scratch/swiftformat-bugs.noindex/negative-value-generic-argument`; the test disables the two rules around it).

Recommendations, in order:

1. **Group C15** (one chunk exchange for 7z `Segments` and RAR `Streams`): both share `KeyedWaiter` and the wait
   helper, so what's left to unify is the publish/fail/release skeleton.
2. **Group D** (trim `AsyncLimiter`, the `AsyncByteTransform` family): mechanical, and it shrinks what the shared
   helpers have to stay consistent with.
3. **`PascalBytes<let count: Int>`** as a `@BinaryRecord` field (a length byte and `count` bytes: StuffIt classic's 31,
   MacBinary's and StuffIt split's 63): value generics made `Padding<N>` work unchanged in the macro, so this should
   too.
4. **`rethrowing`'s `Mapped` type**: it isn't inferred from the enclosing `throws(E)`, so transforms name their type
   (`{ _ in MQTTError.malformed("…") }`, not `.malformed`). Untried: whether any overload lets the caller's context
   fix `Mapped`; a probe first.
5. **The three increases left** (ZIP extended times, StuffIt Open-solid, HTTP dates): each 2–3%; look with
   `Tools/calls` when next in those files.
6. NativeISO8601's `Timestamp` entry point, still left until a client wants it.

Wished for by the implementers, all done but the last: ~~`rethrowing` for `~Escapable` results~~; ~~a byte-count
`Padding`~~; ~~`RawSpan.read(Byte.self, at:)`~~ (`byte(at:)`); ~~a span-prefix compare against a `StaticString`~~;
`rethrowing`'s `Mapped` inferred (recommendation 4).

## A. Use what already exists (approved: done, see "Progress")

1. **`rethrowing(as:)` / `rethrowingAsync(as:)` everywhere.** Only Native7z uses them. 78 hand-written
   `do throws(DiskError) { … } catch { throw X(error) }` (NativeAEA 28, NativeRar 13, NativeZipArchive 11, Native7z 7,
   NativeStuffIt 7, NativeMacEncodings 6, NativeArchives 6) and about 100 for `BytesError` (NativeAEA 22, NativeRar 22,
   BytesCompression 18, MQTT 6, others).
2. **NativeStuffIt onto `@BinaryRecord` and readers.** The only format package with neither: a local `enum BigEndian`
   (`Catalog.swift:50`, 65 uses), 18 hand `guard … throw .truncated` bounds checks, hex magics instead of
   `Byte4(ascii:)`, a `little16` built from `BigEndian.byte` (`SelfExtractor.swift:40`). Cold code.
3. **NativeRar flags as `BitFlag`.** 55 raw `flags & 0x… != 0` tests in `Headers.swift` and `Headers15.swift`, no
   `BitFlag`; NativeZipArchive's `ZipFlags` (`ZipArchive.swift:150`) is the pattern.
4. **Stale copies onto existing API:**
   - `HuffmanCodeBuilder.bitSwapped` (BytesCompression) → `bitReversed` (`Builtins.swift`).
   - NativeRar's hand CP437 loops (`Headers15.swift:565-575`, `:670-678`) → `CodePage437.appendUTF8(of:to:)`.
   - Brotli's `Int(bits.read(Crumb.self).rawValue)` (`BrotliStream.swift:656,661,664,680`) → `read(Int.self, as:)`.
   - MQTT's `read(Byte.self).rawValue` (8) → `read(UInt8.self)`.
   - HTTPBytes' byte-swapped hex constants (15+, e.g. `write(0x0A0D as UInt16, as: Byte2.self, .littleEndian)`) →
     `Byte2(ascii: "\r\n")` and friends. Hot: instruction-count check.
   - BytesCrypto's shift-assembled big-endian values (`ASN1DER.swift:284`, `X509Certificate.swift:811`,
     `RSA.swift:200`) → `read(_:byteCount:_:)`. X.509 instruction-count check.
   - Disk's Decmpfs header (`Decmpfs.swift:366-399`, 15 `storeBytes`) → `@BinaryRecord`.
5. **`forEachClaimed` where it's missing:** Disk's `PostPasses.inLanes` (a static strided partition of file-system
   calls of uneven cost: possible imbalance, measure first) and NativeAEA's `Authenticate.swift:41-67` claim loop.

## B. Small new shared API (approved: done and measured, see "Progress"; the items as first proposed)

6. Public `rotatedLeft(by:)`/`rotatedRight(by:)` on `FixedWidthInteger` in Bytes beside `bitReversed`; delete ~10
   copies (SHA, XXH32/64, BLAKE2, Scrypt, AES bitsliced, NativeStuffIt). Per-function instruction counts.
7. Bounds-checked `RawSpan.byte(at:)`: replaces BytesCrypto's `byteOffsetLoad` (36), NativeStuffIt's
   `BigEndian.byte`; 328 `load(fromByteOffset:as: UInt8.self)` sites are candidates.
8. BytesAsync: `WaiterQueue.resumeAll()` and a check/park/recheck wait helper: 11 hand wake loops, ~6 copies of the
   lost-wakeup-critical recheck (7z, RAR, StuffIt, `ParallelBlockDecoder`, `ParallelStreamSource`, Disk `JobQueue`);
   the 7z and RAR `Waiter` structs are identical.
9. `AsyncEvent` (set once, many waiters): replaces Disk `Staging`'s `[CheckedContinuation]` (the last one, allocates
   per wait), NativeRar's latch, NativeAEA's one-shot promise.
10. Disk-side format boilerplate: a `DiskFailing` protocol (`init(_: DiskError)` ×7, `isCancellation` ×6, the `.disk`
    description ×4 with inconsistent capitalization: a "same answers" violation); `ExtractionSettings.scheduled(for:)`
    (the writer-count rule in three variants; 7z verification doesn't saturate; Rar, StuffIt, XAR build sources with
    more writers than Disk starts); one failure-mapping loop after `Extraction.run` (5 copies).
11. `CombinableChecksum` split from `RunningChecksum`, so CRC16ARC, CRC64, `BZip2CRC` conform and NativeMacEncodings'
    CRC16 drops its test-only `combine`.
12. Civil-date helpers on `UTCDateTime` (4 copies: `UTCDateTime`, `HTTPDate` ×2, Disk `DOSTimes`). HTTPBytes adopts
    only if its `@inlinable` date code can call it: measure or keep its copy.
13. `LZMAProperties.alone(_:)` and `init(sevenZipProperties:)` (NativeAEA parses the 13-byte header twice, Native7z
    by hand).
14. Smaller: generic `FirstFailure` (5+ copies); fixed-size `AsyncBufferPool` (NativeMacEncodings' `PiecePool` =
    Disk's `LargeFileTable`); `withBackgroundWork` returning the child's value; the CLI interrupt wrapper once in
    `ArchiveCommandLine`; `PascalBytes<N>`; Unix mode constants in Disk; saturating `Int` add; a tab-separated
    manifest reader in BytesTestSupport (12 test copies).

## B in detail: design and decisions

Merged here from the Part B plan (2026-12-15), as built. The user's addition to item 12: **date code entirely
native**, Foundation's `Date` only in tests and benchmarks (as the reference) or where a caller passes one in.

**Dates.**

- `Timestamp` (seconds and nanoseconds since 1970) lives in Bytes, with `Comparable`, `now` (`clock_gettime`), and
  conversions to and from `UTCDateTime`; `init(windowsFileTime:)` moved with it. Disk keeps `init(macLocal:)`,
  `init(appleSingle:)`, and its `timespec` init as extensions.
- Civil arithmetic once, on `UTCDateTime` (public, `@inlinable`): Hinnant's `days_from_civil` and `civil_from_days`,
  `weekday`; `isLeapYear`, `dayCount(inMonth:year:)`, `secondsSince1970(…)` rewritten on them. All wrap rather than
  trap outside their exact range (±2³¹ years). NativeISO8601 keeps its own (no Bytes dependency).
- `TimeZoneRules` (Bytes; parsing only, no file access): `init(tzif:)` reads RFC 8536 versions 1–4 (the 64-bit body
  when present) and the footer's POSIX rule, which is evaluated (macOS's tables end in 2037, DOS dates in 2107);
  `init(posixRule:)` takes `std offset [dst [offset] [,start[/time],end[/time]]]` with `Mm.w.d`, `Jn`, `n`, times
  −167…167 h, quoted names, and negative DST; `init(fixedOffset:)`, `utc`. Transitions are a sorted `[Int64]` with
  `[Int32]` offsets, searched in binary; rule years are computed on demand. Leap seconds are ignored, as Foundation
  ignores them. Rules are computed within ±2⁶⁰ s; farther times read as that end.
- Wall time to UTC as `Calendar.date(from:)` resolves it: at a transition at UTC `T` from offset `a` to `b`, a wall
  time `w` reads with `a` if `w < T + max(a, b)`, else `b` (a gap's times take the offset before, so 02:30 in a
  spring-forward gap is 03:30; an overlap's its first occurrence). Thresholds keep a running maximum, so the search
  holds for hostile files. `period(containingLocal:)` returns the run of wall times sharing the offset, for caches.
- Loading (Disk, `TimeZones.swift`), as Foundation's `TimeZone.current` does, not libc: `TZFILE` as an identifier;
  `TZ` through Foundation's abbreviation table, then as an identifier; else `/etc/localtime` (the file itself, which
  is a copy on some Linux systems); else UTC. An identifier is `GMT`, a `GMT`/`UTC` offset with
  `tryParseGMTName`'s quirks, or a zone file other than `posixrules` named in its exact case (checked with `readdir`
  per component). A POSIX string or path in `TZ` is ignored, which keeps every answer the converter gave before. One
  parsed zone per process, behind a `Mutex` keyed by `TZFILE` and `TZ`: a directory parse costs no system calls or
  allocations for its zone after the first.
- `DOSTimeConverter` keeps its shape (made once per directory parse, the zone loaded at the first DOS time, the last
  period remembered) and computes every time: fields normalized as `Calendar` normalizes them (month 13 is next
  January, day 0 the previous month's last day: a linear sum after carrying months), then local to UTC. It returns
  `Int64`: without `Calendar` there's no "no date" case.
- Kept: `Timestamp(macLocal:)` uses libc's `mktime`, the reading Apple's `macbinary` and unar give (the StuffIt and
  MacEncodings references were made with it); moving it would change its answers inside DST gaps.
- The design review's probes: the gap/overlap rule gave 0 mismatches against `Calendar` over every transition
  1979–2108 in ten zones (Apia's skipped day, Troll's 2-hour DST, Dublin's negative DST); out-of-range DOS fields
  0 mismatches in 5.8 M cases; macOS's ICU data and zoneinfo are the same release, and Foundation evaluates footers
  libc doesn't (Nuuk's `M3.5.0/-1`), so libc is never the reference.

**The rest.**

- Rotates are `@export(implementation) @_transparent`, counts `Int`, unsigned only; SIMD rotates (BLAKE2, ChaCha20,
  AES) stay (a splatted shift per width, no second user). BLAKE2's protocol keeps its `rotatedRight(_:)`
  requirement, its `UInt32` witness calling the public one.
- `byte(at:)` returns `UInt8` (every site uses it as a number or compares it with a literal). Sites were chosen by
  receiver type, never by grep: about 55 of the grep's hits were `unsafe` pointer loads.
- The wait helper's closures are `sending` (`(inout sending State, Bool) -> sending R?`, the `Bool` true on the
  recheck), `nonisolated(nonsending)`, `@export(implementation)`; the review's probe showed one `swift_task_switch`
  and no closure allocation, the same as the hand-written loop. Where the fast path returns a different type or
  changes state (StuffIt's `SolidStreams`, Disk's `JobQueue` and `JobStates`' compare-and-swap,
  `ParallelBlockDecoder`) the hand-written waits stay; `AsyncLatch` isn't a loop.
- `AsyncEvent` waits aren't cancelled (the setter always comes, as with BytesAsync's other waits); waiters sit in a
  `WaiterQueue`, not an array.
- `DiskFailing` is `Error, Equatable` with `static var cancelled` and `static func disk(_:)` (enum cases satisfy
  both). AEAError doesn't conform: a generic `E(error)` would take the extension's init and skip AEA's `.endOfFile`
  and `.unsafePath` mapping. AEA's descriptions stay lowercase.
- `scheduled(for:)`: writers `max(1, min(writers, usefulWriters))`, width `max(1, min(width, writers))`. AEA (then
  clamped by its buffer pool) and MacEncodings (capped at 4) keep their extra clamp. ZIP's and XAR's failure loops
  keep their own: a tag means something else there.
- `FirstFailure` keeps the first; `ExtractionContext`'s two and the lowest-index variants (the minimum wins) stay.

## C. Larger refactors (adversarial review each)

15. One chunk exchange for 7z `Segments` and RAR `Streams` (same publish/fail/release skeleton, ~700 lines). After 8
    (now done: both wait through `KeyedWaiter` and `wait(in:until:park:)`). Recommended next.
16. One binary range coder for StuffIt X's Iron and Darkhorse (identical).
17. An embedded restoration-policy options struct (`restoresOwnership`, `existingItems`, … in 5–6 formats). Umask
    rules differ on purpose (tool matching): not unified blindly.

## D. Trim the public surface

18. `AsyncLimiter`/`withPermit` and the `AsyncByteTransform` family (273 lines) have no non-test clients: `package`
    or delete. `GroupShuffle` possibly the same (unconfirmed). `AsyncQueue`/`AsyncHandoff` generic members use
    `@inlinable` where the style rule says `@export(implementation)`.

## E. Swift Evolution, merged and in flight

**Already adopted:** SE-0525 (`ByteOrder`, `ConvertibleFromBytes`), SE-0516 `Iterable`, `UTF8Span`,
`Mutex`/`Atomic`, `InlineArray`, integer generics, `UniqueArray`, the noncopyable `Continuation` (SE-0528).

**Now (6.4):** prepare for SE-0525's acceptance changes (the `fromByteOffset:` default removed: 92 load sites; plain
`BitwiseCopyable` `storeBytes` becomes `@unsafe`); SE-0504's cancellation shield where cleanup awaits after
cancellation.

**Reshape now, swap when it ships:** SE-0558 bulk `MutableRawSpan.update…` ↔ `copyBytes(from:toByteOffset:)` (read
the exact signatures first); PR #3616, async pointer APIs on spans (open, updated 2026-12-08) ↔ `withLentBytesAsync`,
`withLentFreeCapacityAsync`, `ByteBuffer.fill`.

**With 6.5:** SE-0557 `Hasher` over `RawSpan` (byte-group hashing); SE-0551 `Span(ofOne:)` (single-value stores);
SE-0543 `InlineArray: Hashable`; SF-0042 `Data` from `RawSpan` (BytesFoundation); SE-0564 split continuations, only at
chosen sites: its `onCancel` conflicts with the deliberate waits cancellation can't reach (`forEachClaimed`'s docs).

**Watch:** SE-0568 cancellation scopes (in review); PR #3606 synchronous `withTaskCancellationHandler`; PR #3492
`borrowWithUnsafeBytes` (removes `unsafe RawSpan(_unsafeBytes:)` once PR #3145 lifetimes lands); PR #3379 aliased
spans and `Cell` (a future safe `LentMutableSpan`); PR #3574 `Equatable` spans (non-secret compares only); PR #3287
`AsyncStream` typed throws.

**Keep ours:** `Lent*` (no `Sendable` borrowed span in the stdlib), `bitReversed` and rotates (no current proposal),
hex and Base64, `ByteGroup`, `ByteBuffer`/`RawStorage` (`UniqueArray` has no cursor, alignment, or compaction),
`TimeZoneRules` and `Timestamp` (swift-foundation's rules-based zones and `Date` aren't separable from Foundation).

## Rejected by the reviewers

Renaming operators; a generic LZ window, polynomial-generic CRC, or one `BitWriter`; HPACK on `HuffmanTable` (codes to
30 bits); moving `WordReads` into Bytes (LESSONS 2026-11-24); Disk's `JobQueue` on `AsyncQueue` (measured low-water
wakeup); typed `throws(Closed)`; `AsyncSequence` adapters; a generic producer-plus-consumers helper; unifying
per-format mode and umask rules; widening `Bits` with arithmetic or iteration (no client uses it).
