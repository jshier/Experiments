# Bytes and BytesCompression: open API and performance items (2026-11-25)

What remained unimplemented after the unification and the 2026-11-24 improvement cycle, checked against the sources on
2026-11-25. The candidates came from `Bytes-Survey-2026-11-24.md`, the open items carried from `Library-Survey-2026-11-23.md`,
`BytesCompression-Fix-Plan-2026-11-23.md` (complete), `BytesCompression-Review-2026-11-23.md`, and the "not done" notes
in both packages' RESULTS.md. Two read-only agents checked each item's status in the code, with evidence. Sizes in
brackets are the surveys'. Instruction counts are probes'; no cycles were measured, so every performance item needs a
baseline first. File and line references are as of this date.

## Done

1. **A reused `Decompressor` gives memory back** (2026-11-25, BytesCompression/RESULTS.md "Memory given back").
   Workspace allocations of 9 MiB or more are mapped, so dropping a decoder unmaps its window. New
   `Decompressor.releaseMemory()` and `ChunkedDecompressor.releaseMemory()`.
2. **Brotli positions past 2^32** (same section). Wrapping is harmless (every comparison is a wrapping difference).
   Shown by `BrotliEncoder.setStreamBase(_:)` tests and 4.5 GiB bulk streams, Brotli and gzip (ISIZE modulo 2^32).

3–5, 16–17. **Block loads, `cmeq` matching, the pattern search, `ByteMatches`, a typed view** (2026-11-25,
   `Bytes/Benchmarks/RESULTS.md`; plan and reviews in `Scan-Items-Plan-2026-11-25.md`). Scans and `byteBlock(at:)`
   load unchecked under their bounds; `matching(_:)` is one `cmeq`; candidate blocks get an exact match for all 16
   offsets at once (not a per-candidate walk, which lost when dense); `ByteMatches(_: SIMDMask)`; `RawSpan.chunks(of:)`
   and `ByteBlock(_: InlineArray<64, UInt8>)`, used by SHA and the checksums. Departures: `matching(lessThan:/atLeast:)`
   not added (they are `matching(in:)`); `WordReads`' unchecked loads stay in BytesCompression; GHASH keeps its checked
   loads (the view made it worse).

6, 22, 26. **The SDK's `Continuation`, scoped resources, buffer leases** (2026-11-25, `Bytes/Benchmarks/RESULTS.md`,
   BytesCompression's, Disk's, NativeAEA's and NativeZip's RESULTS.md; plan, review, and what changed in
   `Async-Leases-Plan-2026-11-25.md`). Every wait in BytesAsync and its clients is on macOS 27's noncopyable
   `Continuation`, through `wait(in:_:)`; `WaiterQueue` and `AsyncQueue` rings wrap by compare; `withPermit`;
   `AsyncIndexPool` closable (`acquire() -> Int?`); `BlockBufferPool.Buffer` leases, carried by a noncopyable
   `DecodedBlock`. Departures: no index lease from `AsyncIndexPool` (Disk's large-file slots are shared by a count, not
   held by one task); `perform(on:)` stays on `UnsafeContinuation` (an escaping Dispatch closure can't consume it);
   the sinks keep buffer indexes they're lent. Clients' rows flat; contended BytesAsync rows within the scheduler's
   noise (an A/B in one process). Two compiler bugs filed locally (`~/Scratch/swift-bugs/` 29, 30).

Found on the way: Homebrew's libzstd 1.6.0 makes the same frames as 1.5.7 with 2–18% fewer instructions. Our encoder
is now 2–9% behind it in time on dickens, mozilla, and x-ray (`Benchmarks/RESULTS-zstd-encoder.md`, "libzstd 1.6.0").
That gap is a new item (13a below).

10, 11, 13a. **zstd against libzstd 1.6.0** (2026-11-25, `BytesCompression/Benchmarks/RESULTS-zstd-encoder.md`,
   "Against libzstd 1.6.0"). Blocks go straight into the caller's output when it has room for every reservation (10);
   `decodeWeights` takes its state as arguments (11); the encoder is at or ahead of 1.6.0 in cycles on large files,
   streams, 1 KB and varied 4–64 KB bodies, and random input, and the decoder on every row (13a): runtime hash
   multipliers, index-space positions, carried loads, an inline literal copy, dfast's long candidate fetched a
   position ahead with complement-coded validity, fused copy and XXH64 for raw blocks. Two pre-existing encoder bugs
   fixed with tests: a frame after a `compressAll` that threw was corrupt; tied Huffman symbols could swap lengths
   (libzstd's sort cutoff is 165, not the 166 its comment says). Left: instructions +1–5% outside the search loops;
   repeated small bodies measure the branch predictor's memory (judge by varied bodies). Tests no longer use
   `@testable` or `@_spi` anywhere; `-enable-testing` is gone from the docs and `Tools/toolchain test`.

27, 25, 24, 15. **Errors, `Compressor`'s gaps, detection and gzip headers, `decompressAll`'s reservation**
   (2026-11-25, `BytesCompression/RESULTS.md`; plan and both reviews in `API-Items-Plan-2026-11-25.md`).
   `BytesError.checksumMismatch` and `.unsupported` (one rule: reserved-for-later is unsupported, ruled-out is
   corrupt), every codec's sites and the clients' mappings; `Compressor.init(for:)`, `releaseMemory()`,
   `compressAll(_:) -> [UInt8]`, `maximumCompressedSize`, `zstdForHTTP` both ways, one parameter rule; SocketStream on
   `Compressor`/`Decompressor` with zstd; `DecompressionFormat(detecting:)`; public `GzipHeader` read and written; a
   `maximumSize` that's a limit, not a reservation. Departures: no `truncated` case (`insufficientData` is that), no
   `LocatedBytesError` in the codecs (a payload on every hot path), LZFSE's block sizes not read for item 15 (needs its
   tables decoded), `CompressionFormat` takes no gzip header (the encoders do), Bytes-Survey's
   `ArchiveKind.compressedFile` (single-file archives in the app) still open. Cost: DEFLATE streams +65 instructions
   each (0.12% at 64 B); zstd still ahead of libzstd 1.6.0.

18–21, 23. **`ByteBuffer` growth and copies, checked `RawStorage`, text and word helpers, the lending names,
   cancellation** (2026-11-25, `Bytes/Benchmarks/RESULTS.md`; plan, review, and what changed in
   `Bytes-API-Items-Plan-2026-11-25.md`). `ByteBuffer.reserveCapacity`/`append(copying:)`/`withFreeCapacity`,
   `[UInt8].append(writingUpTo:)`; `RawStorage.pointer` checked, with range-checked span accessors;
   `String(decoding: RawSpan, as:)`, `StaticString.bytes`, `UInt64(littleEndianBytes:)` and kin; `read(utf8ByteCount:)`;
   one-compare bit counts; `withLentBytesAsync`/`withLentFreeCapacityAsync`; `CancellableError<Failure>` in Bytes in
   place of `BytesError.cancelled`. Adopted by `ChunkedDecompressor`, HTTPPayload's buffers, Disk, the block decoder,
   HTTPBytes (`immortalSpan` gone), HPKE, NativeAEA, MQTT. Departures: no `withWords(of:)` (`chunks(of:)` plus the word
   initializers are that); `CancellableError` lives in Bytes, not BytesAsync (BytesCompression's stop-aware composite
   reports a stop, and BytesCompressionAsync needed no new import); Murmur64 and `StaticFieldEntries` unchanged (loads
   that already fold; a table of addresses). Counts flat in every client; one malloc fewer per chunked gzip body.

7, 8. **AES-CTR with 12 blocks in flight; the async append without zeros** (2026-11-27, `Bytes/Benchmarks/RESULTS.md`;
   plan and review in `AES-Depth-and-Async-Append-Plan-2026-11-26.md`). AES-128-CTR −18%, AES-256-CTR −25% (now
   ahead of CommonCrypto); `transform(_:appending:)` −18 to −29% instructions on its new rows, with geometric growth in
   both appends and `minimumOutputCapacity` honored by the async adapters. Departure: AES-GCM's stitched loops are bound
   by vector throughput, not chains or the GHASH recurrence (tested: −7% instructions, no time; moving lane work into
   vectors made open 18% slower), so they're unchanged.

9. **Short back-references from registers, Base64's complemented window, CRC-32 with 12 lanes** (2026-11-27,
   `Bytes/Benchmarks/RESULTS.md`; plan and review in `Item-9-Plan-2026-11-27.md`). Distances 1–15 repeat their pattern
   with two `tbl`s (back-reference rows 2–5x faster, DEFLATE on x-ray −2.6%, Brotli level); Base64 decoding −6 to −12%
   from 1 KB up; CRC-32 −11%, level with libdeflate. Departure: scalar `crc32x` streams beside the fold not built
   (in-cache only, never a bottleneck).

Survey bugs 1–3 and its volume matrix. **Extraction onto exFAT and FAT** (2026-11-27, Disk/RESULTS.md; plan,
review, and outcome in `Extraction-Volumes-Plan-2026-11-27.md`). Hard links the volume refuses are copies; links and
FIFOs it can't hold, flags it refuses, and items it can't quarantine are counted (`VolumeShortfalls`), printed by the
CLIs, and the user's concerns shown by the app. Also fixed: publishing (no exclusive rename there), `.xip` and other
compressed files (written plain), and unwrapping past AppleDouble `._` files. Open: `ENOSPC`, colliding names.

## Performance: Bytes

3. ~~**[H] Block loads are checked one by one.**~~ (done, above).
4. ~~**[H] `ByteLanes.matching(_:)` is still SWAR.**~~ (done, above).
5. ~~**[M–L] `firstByteOffset(of:)` and `lastByteOffset(of:)` test candidates a lane at a time.**~~ (done, above).
6. ~~**[H–M] BytesAsync shadows the SDK's noncopyable `Continuation`.**~~ (done, above).
7. ~~**[M] AES-CTR and stitched AES-GCM run 8 blocks in flight.**~~ (done, above: CTR only; GCM measured and left).
8. ~~**[L] `AsyncByteTransform.transform(_:appending:)` zero-fills every round.**~~ (done, above).
9. ~~Not tried, from RESULTS.~~ (done, above; the `crc32x` hybrid left out).

## Performance: BytesCompression

10. ~~**[M] The zstd one-shot encoder stages each block, then copies it out**~~ (done, above).
11. ~~**[L] `ZstdHuffman.decodeWeights` is a nested function mutating a captured `var`**~~ (done, above).
12. **[M, costly] Brotli ratio.** One block type per category, NPOSTFIX/NDIRECT 0, LSB6 only; qualities 10–11 run as 9.
13. **[L–M] Brotli decode of small inputs.** It was 31% behind Google at 1.6 KB; since then the arena is
    uninitialized, so measure again before working on it.
13a. ~~**[M] The zstd encoder against libzstd 1.6.0.**~~ (done, above; 1.6.0's source changed little on this path:
    its gain was its compiler's).
14. **[L, large] zstd encoder levels 5 and up; DEFLATE levels 10–12** (both clamped).
15. ~~**[L] `Decompressor.decompressAll(_:maximumSize:)` reserves `maximumSize` when the size is unknown**~~ (done,
    above).

## API: Bytes

16. ~~**`ByteMatches` is high-bit only.**~~ (done, above).
17. ~~**A public typed block view.**~~ (done, above).
18. ~~**`ByteBuffer` gaps.**~~ (done, above).
19. ~~**The sync/async `withLentBytes` name clash.**~~ (done, above).
20. ~~**`RawStorage` vends pointers only.**~~ (done, above).
21. ~~**Missing helpers.**~~ (done, above).
22. ~~**Scoped resources.**~~ (done, above).
23. ~~**Small cleanups.**~~ (done, above).

## API: BytesCompression

24. ~~**Format detection and gzip headers.**~~ (done, above).
25. ~~**`Compressor` gaps.**~~ (done, above).
26. ~~**`BlockBufferPool` hands out `Int` indices.**~~ (done, above).
27. ~~**Error vocabulary.**~~ (done, above).
28. **Smaller items:**
    - ~~`ParallelDeflateDecoder.decompressAllConcurrently` is `package`.~~ (correct as is: no caller outside the
      package; 2026-11-28.)
    - No streaming `ParallelBrotliEncoder`.
    - ~~`XZCursor.integer()` should use Bytes' LEB128.~~ (done 2026-11-28: `XZCursor` reads through an
      `AlignedBytesReader`.)
    - The `Deflate.swift:49` doc says "0 through 12".
    - No DocC catalogs for BytesCompression or BytesCrypto.

## Narrowing (Bytes; do last)

29. **Still `public` with no outside client:**
    - `LentMutableSpan`.
    - `AsyncByteTransform` and its three adapters.
    - `InPlaceByteTransform`, `FusedPipeline`, `mapError`/`promoted(to:)`.
    - `RunningChecksum`, `ByteRepresentable`, `Byte9`, `Byte11`–`Byte15`.

## Macros

30. ~~**Generated code uses `@inline(__always)`, not `@inline(always)`.**~~ (done 2026-11-28: `@inline(always)`, and
    Bytes' record wrappers too; Writeups/Macros-Plan-2026-11-28.md.)
31. **Expansions, ranked** (2026-11-28: `@Magic` and ASCII octal/hex fields done; trailing spans, validation with the
    client's errors, and merged magics measured or traced and not built; the rest left, below; see the plan):
    - One-of magics merged into one compare.
    - Trailing `RawSpan` fields.
    - `validate()` with the client's errors.
    - Writing into an `InlineArray`.
    - Conditional fields.
    - TLV unions.
    - Odd `@BitFields` widths.

## BytesCrypto

32. ~~**An `AEAD` protocol**~~ (done 2026-11-28: `AEAD.swift`, Codecs-Crypto-Plan phase 2).
33. **An X.509 chain validator** (`bytesEqual` in place of the byte loop: done 2026-11-28).
34. **Missing primitives:** X25519, Ed25519, SHA-3 (RSA-PSS verification, ECDSA signing, and SHA-224 done
    2026-11-28, Codecs-Crypto-Plan phase 3).
35. ~~**Secrets and serializers**~~ (done 2026-11-28: `SecretBytes`, `secureZero`, fixed-size key and signature forms;
    Codecs-Crypto-Plan phase 2).
36. **The C shims to `Builtin.int_aarch64_*`.**
41. ~~**[M–H] P-256 signing and key generation by a precomputed generator table**~~ (done 2026-11-28: a signed 7-bit
    comb, 37 windows × 64 entries scanned with NEON masks; signing 168 → 21 µs against BoringSSL's 16, key generation
    12 µs against 11; CryptoComparison/RESULTS.md, phase 3 and the final run). What's left is the field product
    (C against BoringSSL's assembly).

## Allocations and system calls (left from the 2026-11-28 surveys)

The fixes that cost nothing are done (Disk/RESULTS.md and BytesCompression/RESULTS.md, "allocations and system
calls"). Left, each new concurrency, unsafe code, or API, so each needs a review:

37. **[L–M] Disk writers made on demand**: about 6 mallocs a writer that never gets work (a 2-file extraction still
    starts every writer).
38. **[M] Extended attributes read up front** in Disk's copy and metadata paths: 11 → 7 calls a file.
39. **[L] `dispatch_apply_f` through a C shim** for ParallelDeflate's multi-chunk rounds: about 3 of 5 mallocs a round
    (the closure box and two block copies; libdispatch's continuations stay). Tiny beside compressing the round.
40. **[L] The rest of the compression survey**: task frames overflowing their first slab (1–2 a decoder task), the
    shape analysis' small arrays (about 8 an xz stream), Brotli's decoder (13 mallocs when made; clients reuse it).

## Features no client asks for

- zstd dictionaries.
- xz filters other than LZMA2.
- ~~The standard LZ4 frame format.~~ (done 2026-11-27: `LZ4FrameDecoder`, Archives-Plan step 6.)
- LZMA, bzip2, and LZ4 encoders.
- Parallel decoders: zstd, xz, and bzip2 decode in parallel when a file has more than one unit (`ParallelStreamSource`,
  2026-11-27); left: single-member gzip through `ParallelDeflateDecoder`, and Brotli, which has no independent units
  (impossible). Planned in Writeups/Codecs-Crypto-Plan-2026-11-28.md.

## Benchmarks the performance items need

- Codec rows streamed at 1,448 and 16 KB.
- Flushed message streams.
- Worst-case encoder inputs.
- Hash rows at remainder sizes.
- A BytesAsync stress test. (Done: `WaitingBulkTests.everyPrimitiveUnderLoad` and the `Async:` rows.)

## Next

Items 3–5 with 16–17 are done (above; baselines `scan-before*` → `scan-after*` in Bytes, BytesCompression,
HTTPBytes/Benchmarks, and MQTT), and so are 6 with 22 and 26 (`async-before` → `async-after` in Bytes, Disk, and
NativeAEA), 10–11 with 13a (`zstd-before` → `zstd-after` in BytesCompression), and 27, 25, 24 with 15 (`api-before` →
`api-after` in BytesCompression and SocketStream), and 18–21 with 23 (`bytesapi-before` → `bytesapi-after` in Bytes,
HTTPBytes/Benchmarks, MQTT, NativeAEA, Disk, and SocketStream; BytesCompression's against `api-after`), 7 and 8
(`ctr12-*`, `append-*`), and 9 (`short-*`, `b64-*`, `crc-*`), and the survey's extraction bugs with its volume matrix
(`vol-old-1` → `vol-new-1` in Disk). Narrowing (29) goes last.
