# One shape for BytesCompression's decoders (plan, 2026-12-10)

Goal (the user's words): "All the decompressors should follow a similar design so they can be easily integrated with
other tools like Nunarchiver", with common patterns such as returning the progress value rather than `Int`. This plan
states the convention every BytesCompression decoder follows, surveys where each stands, and specifies the changes,
`RAR5Decoder` first. Reviewed, then implemented with the changes in "Decisions after review" (the end), which
override the sections above where they differ; superseded text is marked there.

Machine for every measurement it asks for: Apple M3 Ultra, macOS 27.2.1, Swift 6.4.4, Xcode 27.3 (`sysctl` before
recording, as always).

Marks: **[read]** verified by reading the code at the cited line; **[judgment]** a design choice or estimate;
**[unverified]** believed but not checked.

## 0. What the survey found, in short

- **The shape already exists.** Every streaming decoder but RAR5's has `decompress(_:into:) -> TransformProgress`,
  `reset()`, `isFinished`, `maximumUnitByteCount`, and a `ByteTransform` conformance whose `.finish` means "the input
  has ended" [read]. Zstd and LZMA are the closest to complete (limits at `init`, per-stream parameters in
  `reset(…)`, `.limitExceeded` before allocating) [read].
- **Clients already integrate through one type.** NativeZip, Native7z, NativeAEA, Disk, HTTPBytes, and SocketStream
  reach every codec through `Decompressor`/`DecompressionFormat` (and `ChunkedDecompressor`); NativeRar is the only
  client that drives a per-format decoder directly [read: grep of client `Sources/`]. Nunarchiver touches no decoder:
  it goes through NativeArchives' `Archive.Reader` enum (`NativeArchives/Sources/NativeArchives/Archive.swift:106`)
  [read].
- **Most per-format decoders are `package` or internal.** Public: `DeflateDecoder`, `BrotliDecoder`, `ZstdDecoder`,
  `RAR5Decoder`, `ParallelDeflateDecoder`, `Decompressor`, `ChunkedDecompressor`, `PBZ`, and BytesCompressionAsync's
  engines. `LZMADecoder`, `XZDecoder`, `BZip2Decoder`, `LZMA2Decoder`, `LZFSEDecoder`, `LZBitmapDecoder`,
  `LZRAVENDecoder`, `LZ4Decoder`, `LZVNDecoder` are `package`; `LZ4FrameDecoder`, `LZWDecoder`, `AppleFrameStream`
  internal [read]. `DeflateDecoder(variant:)` (Deflate64) is `package` (`DeflateDecoder.swift:83`) [read]; the public
  route is `Decompressor(for: .deflate64)`.
- **RAR5Decoder is the outlier** on every axis the brief lists, all confirmed [read], plus two the brief didn't list:
  its `CodecWorkspace` is zeroed at creation (`RAR5Decoder.swift:92`, `Workspace.swift` default `zeroed: true`), so
  NativeRar's recreations also memset ~0.5 MB each; and the "zeros (4.56 GB)" benchmark input has a 6 GiB dictionary
  (`RAR5Benchmarks.swift:154`), so a 4 GiB default limit must be raised by the fixture.
- **Two client-facing gaps outside RAR5:** a zip LZMA entry decoding past its recorded size throws `.limitExceeded`,
  which BytesError reserves for the caller's limits (NativeZip remaps it, `ZipDecoder.swift:359-363`); and
  `Decompressor` can't pass LZMA/xz dictionary limits (fixed 256 MiB defaults, `Decompressor.swift:344, 348`).

## 1. Survey

Errors use BytesError's own definitions (`Bytes/Sources/Bytes/BytesReader.swift:16-49`): `insufficientData` the input
ended inside the stream; `insufficientCapacity` a whole-buffer call's output is too small; `limitExceeded` a limit the
caller set (or the most a decoder can address); `invalidValue` corrupt data, a call invalid in the state, or a
parameter out of range; `mismatch` a size or count other than the stream or container states; `checksumMismatch`;
`unsupported` valid but not implemented, reserved for future use, or streaming a whole-buffer format.

"TP" = `TransformProgress`; "BT"/"RBT" = `ByteTransform`/`ResettableByteTransform`. All [read] unless marked.

| Type (access) | ~Copyable / Sendable | Configure, start | Streaming call | One-shot | BT | Caller limits | `releaseMemory` | Stated size | Errors of note | Memory | Clients |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `DeflateDecoder` (public) | yes / **no** | `init(format:)`; `package init(variant:)` (Deflate64); `reset()`; `package reset(format:)` | `decompress(_:into:) -> TP`; `decompress(_:into:historyCount:) -> TP` | `decompressAll -> Int` (consumed) | BT+RBT, `@inlinable` (`Transforms.swift:26,130`); unit 289 B | none (32/64 KiB window fixed) | no | gzip ISIZE → `mismatch` | `unsupported` for zlib preset dictionaries, reserved gzip flags | `StagingBuffer` window + tables | via `Decompressor`: NativeZip 8/9, Native7z, NativeAEA zlib, HTTPBytes, SocketStream, Disk |
| `BrotliDecoder` (public) | yes / **no** | `init()`; `reset()` | `decompress -> TP` | `decompressAll -> Int` | BT+RBT `@inlinable` (`Transforms.swift:82,132`); unit 451 | none (format caps the window at 16 MiB) | no | none | `invalidValue`, `insufficientData` | `StagingBuffer` 512 KiB growing to the window; table arena | HTTPBytes, SocketStream via `Decompressor` |
| `ZstdDecoder` (public) | yes / `@unchecked` (`:506`) | `init(maximumWindowSize: = 128 MiB)` (not validated); `reset()`, `reset(sizeHint:)` | `decompress -> TP` | `decompressAll -> Int` | BT+RBT in `ZstdDecoder.swift:483-502`, **not** `@inlinable`; unit 1 | `maximumWindowSize` → `limitExceeded` before allocating | no (`windowCapacity` public for tests, `:89`) | content size → `mismatch`; `sizeHint` bounds the window only (matches past it → `invalidValue`) | `unsupported` dictionaries, reserved bit; `checksumMismatch` | `GrowableWorkspace` window, carry, block tables | NativeZip 93, HTTPBytes (`zstdForHTTP`), SocketStream; `ParallelStreamSource` frames |
| `LZMADecoder` (package) | yes / `@unchecked` (`LZMAStreaming.swift:622`) | `init(maximumDictionarySize: = 256 MiB)`; `reset(properties:uncompressedSize:maximumSize:)` throws; `reset()` | `decompress -> TP` | via `LZMA2Decoder.decompressAll` | RBT (`:624`); unit 20 | `maximumDictionarySize` → `limitExceeded` when the window must keep more | no (`Decompressor.takeWindow` frees) | `uncompressedSize` exact (overrun `invalidValue`); **`maximumSize` (zip end marker) overrun → `limitExceeded`** (`:575`) | failure remembered until reset | `LZMAWorkspace` model, `LZMAWindow` | NativeZip 14, Native7z LZMA |
| `XZDecoder` (package) | yes / `@unchecked` (`:380`) | `init(maximumDictionarySize:)`; `reset()`, `reset(sizeHint:)` | `decompress -> TP` | via `LZMA2Decoder` | RBT (`:382`); unit 65,542 | as LZMA | no | block/index sizes → `mismatch`; `sizeHint` bounds the window | `unsupported` filters, check types | shares the LZMA window in `Decompressor` | NativeZip 95, NativeAEA LZMA segments and pbzx, Native7z LZMA2 (synthesized xz) |
| `LZMA2Decoder` (package) | yes / `@unchecked` | `init()` | — | `decompressAll(_:properties:into:decodedSize:maximumSize:)`, `decompressAll(_:into:)` (xz) | — | — | — | `maximumSize` overrun → `limitExceeded` (`LZMA2Decoder.swift:362-363`) | | output is the window | `Decompressor.decompressAll` for `.lzma`/`.xz` |
| `BZip2Decoder` (package) | yes / `@unchecked` (`BZip2Decoder.swift:97`) | `init()`; `reset()` | `decompress -> TP` | `decompressAll(_:into:decodedSize:)` | BT+RBT (`BZip2Streaming.swift:74,99`); unit 1,324 | none (900 kB blocks) | no | `decodedSize` (one-shot) → `mismatch` | keeps the failure's kind | workspace | NativeZip 12, Native7z |
| `LZ4FrameDecoder`, `LZWDecoder`, `AppleFrameStream` (internal) | yes / `@unchecked` | `init`; `reset()` | `decompress -> TP`; LZ4 frames and Apple frames also `(into:historyCount:)` | `decompressAll` (LZ4 frame, LZW) | LZ4 frame and LZW BT (`LZ4FrameDecoder.swift:476`, `LZWDecoder.swift:323`); Apple frames through `Decompressor.transformAppleFrames` | none | **LZ4 frame only** (`LZ4FrameDecoder.swift:115`: `reset()` then free) | LZ4 content size → `mismatch` | | carries, windows, history buffers | `.lz4Frame`, `.lzw`, `.lzfse`, `.lz4(framed: true)`: NativeAEA, NativeArchives' compressed files |
| `LZFSEDecoder`, `LZBitmapDecoder`, `LZRAVENDecoder` (package, ~Copyable, `@unchecked`); `LZ4Decoder`, `LZVNDecoder` (package, Copyable `Sendable`) | — | `init()` | — (`Decompressor.decompress` throws `unsupported`) | `decompressAll(_:into:[decodedSize:]) -> Int` | — | — | — | `decodedSize` → `mismatch` | | tables | NativeAEA segments, Disk (decmpfs) via `Decompressor.decompressAll` |
| **`RAR5Decoder`** (public) | yes / `@unchecked` (`:1169`) | `init()`; **`start(dictionarySize:extendedDistances:solid:unpackedSize:)`** (`:201`) | **`decode(_:inputEnded:into:) -> Int`** (consumed only, `:265`) | none | **none** | **none**; 64 GiB format ceiling (`:203`) | **no** | **filtered blocks written whole past `unpackedSize`** (`:1153`, `:1158-1165`); decodes on to unrar's write point | `limitExceeded` for a solid file's larger dictionary (`:218-219`); negative sizes accepted; no `- Throws:` on `decode` | `CodecWorkspace` (tables, 256 KiB staging, 8,192 filters; zeroed), window `GrowableWorkspace`, 8 MiB filter memory | NativeRar `DataReader` only |
| `ParallelDeflateDecoder` (public) | yes / **no** | `init(format:lanes:)` | — | `decompressAll -> Int`; async `decompressAll(_:into:on:)` throws `CancellableError<BytesError>` | — | — | — | as DEFLATE | | per-lane states | none in client `Sources/` |
| `Decompressor` (public) | yes / `@unchecked` (`:658`) | `init()`, `init(for:)`; `reset(for: DecompressionFormat)`; `reset()` | `decompress -> TP`; `(into:historyCount:)` | `decompressAll(_:into:decodedSize:) -> Int`; `decompressAll(_:maximumSize:decodedSize:) -> [UInt8]` | RBT (`:660`) | `.zstd(maximumWindowSize:)`, `maximumSize`; **no LZMA/xz dictionary limit** | yes (`:318`) | per format; `decodedSize` (one-shot) → `mismatch` | `unsupported` streaming a whole-buffer format; `invalidValue` before `reset(for:)` | each format's decoder made on first use | every client but NativeRar |
| `ChunkedDecompressor` (public) | yes / `@unchecked` (`:393`) | `init()`; `borrowInput`/`stageInput`/`fillInput`/`endInput`; `start(_:decodedSize:)` | `nextChunk(into:) -> Step` (a pump, not a BT) | whole mode inside | — | as `Decompressor` | yes (`:205`) | `decodedSize` checked **only in whole mode** (`:236-238`) | `insufficientData` after `endInput` | two 1.25 MiB buffers + staging | NativeZip, NativeAEA `CompressedFile` |
| `PBZ` / `PBZError` (public) | enum namespace | `header(_:) throws(PBZError)` | — | — | — | 256 MiB block size | — | block sizes checked | **own error type** with block indices | — | NativeAEA |
| `ParallelBlockDecoder<Stage>`, `StreamBlockSource`, `ParallelStreamSource.make` (BytesCompressionAsync) | final classes, `@unchecked Sendable` | engines; per block `Decompressor.decompressAll(decodedSize:)` | async `nextBlock()` | — | — | memory budgets → `limitExceeded` | buffer pools | per block | errors composed via `BlockDecodingFailure` | `BlockBufferPool` | NativeAEA |

Docs: `- Throws:` present on the public decoding calls of Deflate, Brotli, Zstd, `Decompressor`, `ChunkedDecompressor`
(spot-checked) [read]; absent on `RAR5Decoder.decode` [read]. The DocC catalog
(`BytesCompression.docc/BytesCompression.md`) lists every public decoder but `RAR5Decoder` [read].

## 2. The convention

Derived from `ZstdDecoder` and `LZMADecoder`, which already follow nearly all of it; the rest is what the others do
consistently. It constrains entry points and their contracts, never decode loops.

1. **Naming.** `FormatDecoder` (`RAR5Decoder` stays). Streaming: `decompress(_:into:)`. Whole buffer:
   `decompressAll(_:into:) -> Int` (input consumed), only where the format can decode straight into the caller's
   output. Starting a stream: `reset()` and `reset(…)` with per-stream parameters; never `start`. Size labels:
   `decodedSize` (exact, the container's statement), `sizeHint` (an upper bound used only to size memory),
   `maximumSize` (the caller's output limit). Limits: `maximumWindowSize` or `maximumDictionarySize`, by the format's
   own term, with a `static var defaultMaximum…Size`. [read: these are the names in use; judgment: making them the rule]
2. **Streaming call.** `mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError)
   -> TransformProgress`. Input may be split anywhere; `consumed` covers what the decoder keeps (a carry or staging).
   **Progress rule** (superseded: restated in the decisions, item 2): a call with unconsumed input or free output makes progress (consumed or produced > 0, or a new
   status), except `.needsInput` with all input consumed; so drivers need no stall counters. [judgment, matching the
   documented behaviour of the existing decoders]
3. (Superseded in part: a self-terminating format, RAR5, returns `.finished` without `.finish`; decisions, item 3.)
   **End of input** is signalled only through `ByteTransform.transform(_:into:flush: .finish)`. At `.finish` a decoder
   returns `.finished` or `.needsOutput`, or throws `.insufficientData`; never `.needsInput`. Before `.finish`, a
   concatenating format reports a stream's end as `.needsInput` (existing rule, `Pipeline.swift:61-64`). `decompress`
   never assumes the end: a decoder that needs the end to decode its tail (RAR5, the last ≤ 2 KiB) returns
   `.needsInput` there, and its docs say so. Drivers always end with `.finish`. [judgment]
4. **ByteTransform.** Every streaming decoder conforms to `ByteTransform` and `ResettableByteTransform`,
   `Failure == BytesError`, declares `maximumUnitByteCount` (1 if it keeps partial units itself), and keeps the
   conformance in `Transforms.swift` as a thin `@inlinable` adapter. [judgment: one place; today Zstd's, LZMA's, xz's,
   bzip2's, LZ4's and LZW's sit in their own files]
5. **Limits at `init`**, non-throwing (`precondition(limit >= 0)`: a caller's bug, not data). Exceeding one throws
   `.limitExceeded` before the allocation it would need. A decoder's own addressing ceiling is also `.limitExceeded`
   (BytesError's doc already says "the 2 GiB a decoder can address"). A value inconsistent with the decoder's own
   earlier state (RAR5's solid dictionary over the window made) is corrupt data: `.invalidValue`. [judgment]
6. **reset.** `reset()` starts a new stream with the last parameters and allocates nothing (before any, it does nothing:
   `Decompressor.reset()`, `LZMADecoder.reset()`). `reset(…)` takes per-stream parameters, validates them
   (`.invalidValue` for negative sizes, which come from headers), and may grow memory. Every `decompressAll` starts a
   new stream as `reset()` would (LESSONS, "One-shot reuse"). [read + judgment]
7. **releaseMemory().** Frees what streams grow (windows, carries, filter and staging buffers sized by data), keeps
   fixed tables, and leaves the decoder as after `init` with its limits: a decoder whose streams need parameters
   (LZMA, RAR5) throws `.invalidValue` until `reset(…)`; the others start a new stream. Windows of 9 MiB and up are
   mapped, so this returns them at once (LESSONS, "Giving memory back"). [judgment, matching `LZ4FrameDecoder` and
   `Decompressor`]
8. (Superseded for RAR5: its output isn't cut at `decodedSize`; decisions, item 4.) **Stopping at a stated size.** Where the stream or its container states the decoded size exactly, the decoder never
   delivers past it and reports a different size as `.mismatch` (a size the stream disagrees with, never
   `.limitExceeded`). One documented exception, RAR5: `decodedSize` cuts the output, decoding continues to unrar's
   write point (the window must match unrar's for the next solid file), and a short file isn't an error (unrar's
   rule: the checksum decides; `NativeRar/RESULTS.md`, "never a size check"). `sizeHint` bounds memory only.
9. **Errors**: typed `throws(BytesError)`, each case only in BytesError's meaning (section 1). Containers' framing
   parsers with located payloads (`PBZError`) are the exception, not decoders.
10. **~Copyable and Sendable.** A decoder owning memory is `~Copyable` and `extension X: @unchecked Sendable {}` with
    the comment the others carry ("It owns its memory…, only one owner can use it"); a stateless one is Copyable
    `Sendable`.
11. **Inlining.** Entry points that reach the loops stay non-inlinable (non-generic; default CMO carries them; making
    them `@inlinable` would expose internal state and changes codegen: LESSONS 2026-12-05). Thin adapters over public
    API (`transform`, static unit sizes) are `@inlinable`. Generic drivers over `ByteTransform` are
    `@export(implementation)` (AGENTS.md). New stored properties go after the existing ones, so the hot fields'
    offsets don't move. [judgment]
12. **DocC.** The type: what it decodes, an example with the drive loop, memory and allocation behaviour, the
    stated-size rule. Every public member: summary, `- Parameters:`, `- Returns:` (what each `TransformStatus`
    means), `- Throws:` naming each `BytesError` case and when. The type in `BytesCompression.docc`'s Topics. Run
    AGENTS.md's docc check (`--analyze`, look for "doesn't exist" naming the module's symbols).

### Container adapters

How containers pick and drive decoders today [read]:

| Container | Picks | Drives | Size | End / truncation | Memory | Error |
|---|---|---|---|---|---|---|
| NativeZip | `DecompressionFormat(zipMethod:uncompressedSize:)`, `LZMAProperties(zipHeader:)` + `.zipLZMA` | `ChunkedDecompressor` (borrowed, or staged for decryption) | after the stream (`ZipDecoder.swift:80-85`, `ZipContentSource.swift:224`); remaps LZMA's `limitExceeded` (`:359-363`) | `endInput` → `insufficientData` | `ChunkedDecompressor.releaseMemory` | `ZipError.decoding(BytesError, path)` |
| Native7z | coder ids in Native7z; LZMA2 as a synthesized xz prefix (`CodecStreams.swift:6-10`) | `Decompressor.decompress` in a pull `DecoderStream.read(into:) -> Bool` | `remaining` counter, `sizeMismatch` (`:54-58`) | `.finished` early → `insufficientData`; `input.fill()` false → `insufficientData` | `Decompressor.releaseMemory` after large folders | `SevenZipError.decoding` |
| NativeRar | `Catalog.dictionary` (`Catalog.swift:315-329`, duplicated in `RAR5Benchmarks.swift:96`) | `RAR5Decoder.decode` in a pull `DataReader.read(into:) -> Bool` | trims past-size output (`DataReader.swift:233-239`) | three calls without progress = truncation (`:66, :240-243`) | recreates `DataReader` (`ContentSource.swift:135`, `Planning.swift:367`, `Extraction.swift:428`) | `RarError.decoding(BytesError, name)` |
| NativeAEA | `DecompressionFormat(aeaSegment:)`, `(pbzBlock:)`, `(detecting:)` | `ParallelBlockDecoder` → `Decompressor.decompressAll(decodedSize:)` per block; `ChunkedDecompressor` for `CompressedFile` | `decodedSize` per block | engine's | pools | `BlockDecodingFailure` |

What a container adapter must provide, and what BytesCompression must give it:

- **A mapping from the container's identifiers to decoder parameters, in BytesCompression's `ContainerFormats.swift`**
  (`DecompressionFormat(zipMethod:)`, `LZMAProperties(zipHeader:)`, `(aeaSegment:)`, `(pbzBlock:)`): one place per
  container, used by the container, its benchmarks, and its tests. RAR's is missing (two copies today); 7z's lives in
  Native7z (lower priority: one copy).
- **Per entry:** `reset(for:)`/`reset(…)` with the container's stated sizes; input as it comes (borrowed spans across
  volumes, staged decrypted bytes) through `transform`, the last piece with `.finish`; output counted from
  `TransformProgress.produced` (also what feeds Disk's polled progress counters); the container's checksum.
- **Limits from the archive's options** (NativeRar's `maximumDictionarySize`, a 7z or zip dictionary limit) passed at
  decoder creation; `releaseMemory()` after a large stream instead of recreating its owner.
- **Errors** wrapped with the entry's name, as all three containers already do; no remapping of decoder cases.

Would a common protocol let them share code? **No new protocol now** [judgment]. `ByteTransform` is the protocol, and
`Decompressor` (a closed enum, no existentials, specialized loops) is the run-time choice. What the three pull readers
duplicate is ~20 lines (loop, size count, truncation), and their input sources differ (mapped volume pieces with
per-piece checks and read-ahead, `StreamInput.fill`, staged decryption): a shared driver would need an input-source
protocol, a typed-throws requirement that isn't devirtualized (LESSONS, phase A). What removes real duplication is
(a) RAR5 on `ByteTransform` (NativeRar loses its stall counter and trim), (b) decoders enforcing `decodedSize`
(section 4, item 8: the size checks in NativeZip and Native7z go), and optionally (c) RAR5 in `DecompressionFormat`
(R8) if NativeArchives or Nunarchiver wants one decoder type per worker.

### Risks to measured performance

The repository measures instructions per benchmark; each risk names the rows that would show it.

- Changing a decoder's struct layout (new stored properties) can change hot-field addressing in loops that read
  `self`: new fields last; check `Tools/calls` on the loop functions (no new callees) and instructions ±0.1%.
- Wrapping the consumed-only return into `TransformProgress`: per call, not per symbol (NativeRar calls per piece or
  4 MiB chunk). Expected 0.
- `@inlinable` `transform` adapters: inlined into clients' drive loops, which may change those loops' register use;
  check HTTPBytes' and SocketStream's decode rows when moving Zstd's conformance.
- Size caps (RAR5 filtered blocks; `decodedSize` enforcement): one compare per write-out or per call, never per byte.
- Limit checks in `reset`: per stream.
- RAR5's `.finish` rule: the tail of every file (≤ 2 KiB) already waits for `inputEnded`; unchanged.

## 3. RAR5Decoder, concretely

Benchmarks: BytesCompression `RAR5 decode .*` (Braid, sg2 7 volumes, solid VTK, zeros; "Bytes" and "+ CRC-32"),
`Allocations:RAR5_decode_Braid` (zero mallocs, syscalls, switches); latest p50: sg2 37 G, VTK 8.357 G, Braid 213 M,
zeros 2.113 G (`BytesCompression/RESULTS.md`, 2026-12-10). NativeRar: Verify-solid 8.88 G / 0.86 s, Extract-solid
9.88 G, Verify-7volumes 37 G, Extract-7volumes 47 G, Verify-solid mallocs 16 (p90 threshold 42)
(`NativeRar/RESULTS.md`). Every change below: an interleaved `ab-old`/`ab-new` run of those filters, instructions
compared, times only on an idle machine; `Tools/loops`/`Tools/calls` on `decodeFast`/`decodeOne` unchanged.

**R1. Progress, `ByteTransform`, the end of input.** [judgment on shape; facts read]
- Replace `public decode(_:inputEnded:into:) -> Int` (`:265`) with:
  - `public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) ->
    TransformProgress` (input not ended);
  - `extension RAR5Decoder: ByteTransform, ResettableByteTransform` in `Transforms.swift`: `transform(_:into:flush:)`
    passes `inputEnded: flush == .finish`; `maximumUnitByteCount` 1 (it stages input itself).
- The private loop keeps its body; it returns why it stopped (finished; a write-out waiting for room → `.needsOutput`;
  more input needed → `.needsInput`) with `consumed`, and the wrapper adds `produced = output.byteCount − before`. At
  `.finish`, `.needsInput` can't happen today (every input-ended path finishes, fills the output, or throws
  `insufficientData`: `:308-319`, `:380`, `:391`); assert it in debug and throw `.insufficientData` in release.
- Document: input is exactly the file's packed data (`consumed` counts staged bytes; bytes after the data would be
  staged, unlike other decoders' "input after the end isn't consumed"); the last ≤ 2 KiB wait for `.finish`.
- NativeRar `DataReader.readDecoded`: `transform(bytes, into: &output, flush: ended ? .finish : .none)`; delete
  `stalls` (`:66`, `:240-243`); finish on `.finished`. The test helper `RAR5CraftedFile.decode`
  (`RAR5StreamBuilder.swift:180`) and the benchmark fixture (`RAR5Benchmarks.swift:111-131`) move to `transform`.
- Tests: the crafted suite's three chunkings (whole, 4096/1000, 1 MiB/50) with the helper's stall detector kept as
  the progress rule's check; new: a Braid-sized sample cut at every 1/64 of its packed size with `.finish`, each
  either `.finished` or `insufficientData`, never a loop; a `transform(_:appending:flush:)` decode of Braid equal to
  the chunked output. NativeRar's truncation tests unchanged.
- Measure: RAR5 rows (expect 0 ± noise), allocation thresholds, NativeRar Verify-solid.

**R2. Names and parameters.** [judgment]
- `start(dictionarySize:extendedDistances:solid:unpackedSize:)` (`:201`) becomes
  `reset(for parameters: RAR5Parameters, solid: Bool, decodedSize: Int?) throws(BytesError)`, and `reset()`
  restarts the last parameters non-solid (allocating nothing).
- `public struct RAR5Parameters: Hashable, Sendable { var dictionarySize: Int; var algorithm: Algorithm }` with
  `enum Algorithm { case rar5, rar7 }` (64 or 80 distance codes; a RAR 7 header with the RAR 5 compatibility bit,
  `0x10_0000`, maps to `.rar5`). `init(compressionInfo: UInt64) throws(BytesError)` in `ContainerFormats.swift`:
  version > 1 or a dictionary past 64 GiB → `.unsupported` (NativeRar calls both `unsupportedMethod` today,
  `Catalog.swift:318-326`). NativeRar's `Catalog.dictionary` and the benchmark fixture's copy (`RAR5Benchmarks.swift:96`)
  call it; NativeRar keeps its own message text.
- Tests: a parity test over every `rar-samples` header (old `Catalog.dictionary` against the parser) before deleting
  the old code; `misuse` and existing tests renamed.
- Measure: none expected (per file); NativeRar Open rows.

**R3. A caller dictionary limit.** [judgment on the default]
- `public init(maximumDictionarySize: Int = RAR5Decoder.defaultMaximumDictionarySize)`, default 4 GiB (unrar's
  default limit, NativeRar's option `Extraction.swift:87`), `precondition(0...64 GiB)`. `reset(for:)` throws
  `.limitExceeded` when `parameters.dictionarySize > maximumDictionarySize`, before allocating.
- NativeRar passes `Int(clamping: options.maximumDictionarySize)` and keeps its planning check (`Extraction.swift:336`):
  it fails a stream before any of it is decoded and carries the size (`dictionaryTooLarge`); the decoder's is the
  backstop.
- The 6 GiB-dictionary "zeros" input: the benchmark fixture and its tests pass `maximumDictionarySize: 64 << 30`; a
  test that the default refuses it with `.limitExceeded` before allocating (footprint unchanged).
- Tests: at, one below, one above the limit; a solid file over the limit.
- Measure: none expected.

**R4. Error vocabulary.** [read: current behaviour; judgment: the mapping]
- A solid file's dictionary over the window already made (`:218-219`): `.invalidValue` (inconsistent data). Update
  `RAR5CraftedTests.solidDictionary`'s `.failure(.limitExceeded)` and NativeRar's comment (`DataReader.swift:117`).
- Negative `dictionarySize` or `decodedSize`: `.invalidValue` (today a negative dictionary becomes the 256 KiB minimum,
  `:202`, and a negative size finishes at the first border, `:276`). New tests.
- A dictionary over 64 GiB stays `.limitExceeded` (the decoder's addressing ceiling): `misuse` unchanged.
- `- Throws:` on every public member.

**R5. `releaseMemory()`.** [judgment]
- Frees `window` and `filterMemory`, keeps `workspace` (fixed, ~0.5 MB), sets `windowSize = 0`, `allocatedWindow = 0`,
  `isFinished = false`: decoding then throws `.invalidValue` (the existing guard, `:266`) until `reset(for:)`; a
  `solid: true` reset after it starts afresh, as on a new decoder (unrar's `Init` with no window).
- NativeRar: `DataReader.releaseMemory()` calls it; the three recreations (`ContentSource.swift:135`,
  `Planning.swift:367`, `Extraction.swift:428`) call that instead, saving the ~0.5 MB zeroed workspace each.
- Tests: decode Braid, release, decode again (equal); an exit test that a ≥ 9 MiB window's footprint drops (the
  `DecompressorTests.releaseMemoryGivesALargeWindowBack` pattern); `.invalidValue` after release without reset. Break
  the fix once (comment out the window free) and see the exit test fail.
- Measure: NativeRar Verify-7volumes/Extract-7volumes instructions (expect slightly fewer) and peak memory
  (unchanged); the `windows 4` probe's 1,106 MiB peak unchanged.

~~**R6. No output past `decodedSize`.**~~ Dropped (decisions, item 4): the decoder stays unrar-exact, NativeRar
checksums the overrun. [read: mechanism; judgment: the change]
- `applyFilter` (`:1124-1154`): after `fileWritten &+= length` (unchanged, so the filters' file offsets and the border
  check at `:276` see exactly what unrar's schedule does), set `pendingCount` to
  `min(length, max(0, size − fileWrittenBefore))` when the size is known. When that is 0, skip copying and filtering
  the block (its output is dropped; the window is never filtered). `writeArea` already caps window bytes (`:1088-1098`).
- NativeRar: delete the trim (`DataReader.swift:233-239`); `left -= progress.produced` (never negative: assert).
  `drain()` stays for skipped files; past a file's size the decoder now runs to its write point with an empty output.
  `overrunPerFile` (`Extraction.swift:349`) stays: it budgets window pages decoded past a size, not output.
- Oracle: `RAR5CraftedTests`' streams that write past a size (`filterPastSize`, count 60 for size 10;
  `solidFileDecodedPastItsSize`; `pairAtTheWriteBorder`): each file's expected output becomes the first `size` bytes
  of unrar's (`unrar p -mt1 … | head -c SIZE`, recorded as count and CRC), and every following solid file's bytes stay
  identical, which shows the schedule didn't move. The 100-seed fuzz against `unrar -mt1` (LESSONS, RAR5) rerun with
  per-file trimming; NativeRar's sample survey (197 verify) unchanged.
- Measure: sg2 (the delta filter covers 1.35 GB of its 2.66 GB) and VTK instructions; expect 0 ± noise.

**R7. Docs.** The type's doc rewritten around the `transform` loop and the stated-size exception; `- Throws:`
everywhere; a "RAR" topic in `BytesCompression.docc/BytesCompression.md` with `RAR5Decoder` and `RAR5Parameters`;
AGENTS.md's docc check. PACKAGES.md's BytesCompression row names the new API.

**R8 (optional, after R1–R7; not done: decisions, item 7). RAR5 in `DecompressionFormat`.** [judgment] `.rar5(RAR5Parameters, solid: Bool,
decodedSize: Int?)`, `Decompressor` keeping one `RAR5Decoder` (solid continues its window; `releaseMemory` drops it);
`isStreamable` true, `allowsConcatenation` false, unit 1; `decompressAll` loops `transform(.finish)` (no direct
decode). `ChunkedDecompressor.streamStep` must then call `transform(.finish)` once the input has ended instead of
throwing on `.needsInput` (`ChunkedDecompressor.swift:380`), or RAR5's tail reads as truncation. Worth doing only
if a client wants one decoder type per worker; it adds a case clients' exhaustive switches must handle.

Rejected: sizing a non-solid file's window to its `decodedSize` (LZMA does). The write border is
`min(windowSize, 4 MiB)` (`:217`), so a smaller window changes unrar's write schedule, and with it which filters apply.

## 4. The other decoders' deviations, by how much clients feel them

1. **LZMA's zip end-marker size throws `.limitExceeded`** (`LZMAStreaming.swift:575`, `LZMA2Decoder.swift:362-363`;
   documented at `Decompressor.swift:39-41`). It's the container's stated size, so `.mismatch`. NativeZip's remap
   (`ZipDecoder.swift:359-363`) and `lzmaMaximumSize` go; its generic `.mismatch` mapping covers it. Consider renaming
   the case's `maximumSize` (it isn't a caller limit). [read; judgment on the rename] Measure: NativeZip LZMA rows.
2. **No LZMA/xz dictionary limit through `Decompressor`** (`Decompressor.swift:344, 348` make `LZMADecoder()` and
   `XZDecoder()` with the 256 MiB default, `LZMAStreaming.swift:311`, `XZDecoder.swift:30`). A 7z or zip LZMA stream
   whose window must keep more than 256 MiB fails and the client can't raise or lower it. Add
   `Decompressor.init(maximumDictionarySize:)` (LZMA, xz, RAR5 if R8), keep `.zstd(maximumWindowSize:)` as the
   per-container rule it is (RFC 9659), and pass it from `ChunkedDecompressor.init`. [read: defaults; unverified: no
   archive in TestData exercises it: add a `7zz a -m0=lzma -md=1g` 300 MB case to a generator]
3. **Native7z's raw LZMA2 through a synthesized xz header** (`Native7z/Sources/Native7z/CodecStreams.swift:6-10,
   91-105`): add `DecompressionFormat.lzma2(dictionarySize:)` over the existing chunk decoder (Native7z's RESULTS.md
   proposal). [read]
4. **Sizes enforced by each client while streaming.** `ChunkedDecompressor.start(_:decodedSize:)` checks only in whole
   mode (`:236-238`); NativeZip (`ZipDecoder.swift:80-85`, `ZipContentSource.swift:224`) and Native7z
   (`CodecStreams.swift:54-58`) count and compare. Enforce `decodedSize` in streaming mode in `ChunkedDecompressor`
   and add `Decompressor.reset(for:decodedSize:)` (cap each call's output at what's left, `.mismatch` past it or at
   an early end). The cap needs an output span narrowed to the remaining count: one unsafe rebase per call, no
   per-byte cost. [judgment] Measure: NativeZip extraction rows, Native7z rows.
5. (Dropped: decisions, item 7.) **`releaseMemory()` missing on the public per-format decoders** (`ZstdDecoder`, `BrotliDecoder`; `DeflateDecoder`'s
   memory is fixed, so it needs none). `Decompressor` drops and remakes them (`:318-336`), which is fine for it; add
   `releaseMemory()` to `ZstdDecoder` and `BrotliDecoder` for direct users (none in client sources today). [read]
6. (Dropped: decisions, item 7.) **Not `Sendable`:** `DeflateDecoder` (`:49`), `BrotliDecoder` (`:25`), `ParallelDeflateDecoder`
   (`ParallelInflate.swift:57`): add `@unchecked Sendable` with the standard comment. [read]
7. **`ZstdDecoder` details:** `init(maximumWindowSize:)` doesn't check its argument (`:74`): precondition;
   `windowCapacity` (`:89`) is public only for tests: `package` (tests import plainly and see `package`); move its
   `ByteTransform` conformance (`:483-502`) into `Transforms.swift` as `@inlinable`, measuring HTTPBytes' zstd body
   rows and SocketStream's. [read]
8. **The package decoders** (`LZMADecoder`, `XZDecoder`, `BZip2Decoder`, `LZ4FrameDecoder`, `LZWDecoder`,
   `AppleFrameStream`) already follow the convention; only conformance placement differs (item 4 of section 2) and
   only `LZ4FrameDecoder` has `releaseMemory()`. No change needed while `Decompressor` is their only user. [read]
9. **`PBZError`** (`PBZ.swift:64`): a framing parser's error with block indices, not a decoder's. Kept; the convention
   names it as the exception. [judgment]
10. **`ParallelDeflateDecoder`** is one-shot by design (an engine), with no client in `Sources/`: no streaming form.
    [read]

## 5. AGENTS.md rule (proposed text)

(Superseded: the decisions' final text, item 7.)

- **Decoders share one shape** (`Writeups/Decompressor-Design-Plan-2026-12-10.md`): `~Copyable`, `@unchecked Sendable`;
  limits at `init` (`maximumWindowSize`/`maximumDictionarySize`, `.limitExceeded` before allocating); per-stream
  parameters in `reset(…)` (`decodedSize` exact and never exceeded, `sizeHint` memory only); `decompress(_:into:) ->
  TransformProgress`; the input's end only as `ByteTransform`'s `.finish` (then `.finished`, `.needsOutput`, or
  `.insufficientData`, never `.needsInput`); `ResettableByteTransform`; `releaseMemory()`; `BytesError` cases as their
  docs define them, `- Throws:` on every public call, the type in its DocC catalog. Containers reach decoders through
  `Decompressor`/`DecompressionFormat` and the mappings in `ContainerFormats.swift`. Entry points only: hot loops
  don't change, and every change is checked by instruction counts.

## 6. Order

1. R1–R7 (RAR5Decoder and NativeRar together; one benchmark pass before and after).
2. Section 4 items 1, 2, 6, 7 (small, independent).
3. Items 3 and 4 (new `DecompressionFormat` case and streaming size enforcement: reviewed first, they change public API).
4. R8 only if asked.

## Decisions after review (implemented 2026-12-10)

The user's decisions on the review, and what each became. They override the sections above.

1. **LZMA/xz dictionary limit**: 4 GiB by default (`LZMADecoder`/`XZDecoder`/`Decompressor.defaultMaximumDictionarySize`,
   was 256 MiB), `Decompressor(maximumDictionarySize:)` and `ChunkedDecompressor(maximumDictionarySize:)` pass a
   caller's; a window keeps the dictionary and room, mapped from 9 MiB, so only touched pages cost (bulk exit test
   `largeWindowCostsWhatItTouches`: a 512 MiB dictionary over 8 MiB of output grows the footprint < 32 MiB).
   Generators: `NativeZipArchive`'s `make-fixtures.py` and Native7z's `make-fixtures.sh` make 512 MiB-dictionary cases
   (bulk tests in both and in BytesCompression). Text for `limitExceeded`: NativeZip's `ZipError` says "needs more
   memory to decompress than allowed"; the others' texts are their owners' (`Native7z/Sources/Native7z/SevenZipError.swift:60`,
   `NativeAEA/Sources/NativeAEA/AEAError.swift` ~70–75, `NativeArchives/Sources/NativeArchives/Archive.swift:555`).
2. **Progress rule**: a call given input or output room makes progress unless it returns `.needsInput` with fewer than
   `maximumUnitByteCount` bytes unconsumed (and `Decompressor`'s history exception); drivers keep no stall counters.
   `RAR5CraftedFile.decode` and `rar5Decode` check it on every call.
3. **RAR5 ends by itself**: `.finished` once the last block is decoded and delivered, without `.finish` (the decoder
   walks the staged block headers to see the last one whole); `.finish` matters only for empty packed data and for
   truncation (`insufficientData`). Convention item 3 now reads: self-terminating formats (RAR5, raw LZMA2) return
   `.finished` without `.finish`. `decompress(_:into:) -> TransformProgress`, `ByteTransform`,
   `ResettableByteTransform` as R1. R8 (RAR5 through `ChunkedDecompressor`/`Decompressor`) not done: NativeRar would
   not use it (it feeds volumes' slices and checks its own checksums). Tests: `samplesEndByThemselves`, every sample
   without `.finish` (bulk), `braidCut` (every 1/64th: `mismatch`, or `insufficientData`/`invalidValue`),
   `braidAppending`, `endsByItself`.
4. **No output cut at `decodedSize`** (R6 dropped): the decoder stays unrar-exact. NativeRar checksums the overrun and
   writes only the stated size (a documented divergence: `unrar p` writes it); `NativeRar/RESULTS.md`'s earlier claim
   corrected. unrar 7.30 beta 2's verdicts on four crafted archives are in `OverrunTests`. **Corrected the same day**
   (`NativeRar/RESULTS.md`, "Overrun: give what the checksum covers"): writing only the size let a checksum vouch for
   bytes the caller never got (a header flipped to a smaller size verified and read short, 4 bulk flips). NativeRar
   now gives the overrun after the size's bytes once the checksum matches, as unrar does (`contents(of:)` as `unrar p`;
   extraction writes it, and Disk refuses it for a checksummed file held to its size, which then fails).
5. **Past a stated size is `.mismatch`**: zip's LZMA with an end marker (`LZMAStreaming.swift`'s marker-size stage and
   overrun, `LZMA2Decoder.decodeLZMA`) throws `.mismatch`, not `.limitExceeded`. The parameter is renamed:
   `.lzma(_, uncompressedSize:, endsWithMarker: Bool = false)` (`zipLZMA` passes both). NativeZip keeps
   `sizeMismatch(name, expected:, actual: expected + 1)`, now remapped from `.mismatch` (`lzmaMarkerSize`).
   `BytesError.limitExceeded`'s doc (Bytes, the one Bytes edit, doc only) says a stated size's overrun is `.mismatch`.
   Size hints (`.xz(sizeHint:)`, `.zstd(sizeHint:)`, `.lzma2(sizeHint:)`) only size memory and never throw.
6. **NativeRar's limit on every path** (extract, verify, `contents(of:maximumDictionarySize:)`), 4 GiB by default; the
   decoder's `limitExceeded` (before allocating) becomes `dictionaryTooLarge(name, size)`.
7. **Dropped**: §4 items 5 and 6 (`releaseMemory()` on `ZstdDecoder`/`BrotliDecoder`; `Sendable` on
   `DeflateDecoder`/`BrotliDecoder`/`ParallelDeflateDecoder`). The rule's text below no longer says every decoder is
   `~Copyable` or has `releaseMemory()`, and RAR5 reaching `Decompressor` is optional.
8. **Streaming `decodedSize` in `Decompressor`/`ChunkedDecompressor`** (§4 item 4): **dropped**. The overrun half is
   cheap and the DEFLATE trap avoidable (cap the room at what's left plus one byte, so a stream at exactly its size
   reads its end-of-block; `.mismatch` only for a byte past). The early-end half isn't clean: for the concatenating
   formats (gzip, Zstandard, xz, bzip2, LZ4 frames) `decompress` returns `.finished` at every stream's end, so only
   the caller (`transform`'s `.finish`, `ChunkedDecompressor.endIsFinal`) knows the end is final; the check would be
   split between the decompressor (too much) and its caller (too little), which is the counting clients already do.
   And no client would drop its count: NativeZip reports `sizeMismatch` with the actual size decoded, Native7z counts
   against coders' sizes (not this work's to change), RAR5 doesn't cut (item 4). Not built, so nothing to measure.
9. **`LZ4FrameDecoder`, `LZWDecoder`** conform to `ByteTransform` and `ResettableByteTransform` (they had `transform`
   and `maximumUnitByteCount`). `releaseMemory()` convention: decoding then throws `invalidValue` until the next
   `reset(for:…)` (`Decompressor`, `RAR5Decoder`; `ChunkedDecompressor` until `start`).
10. **RAR5 `releaseMemory()`**: a solid reset after it throws `invalidValue`; a fresh decoder's first file may be
    solid-flagged and starts afresh. It replaced NativeRar's three recreations.
11. **Cancellation**: each call's work is bounded (`RAR5Decoder`: staging of 256 KiB; NativeRar feeds 4 MiB slices).
    NativeRar's instruction counts don't move (interleaved: Verify-solid 8.94 G, Extract-solid 9.92 G, Verify- and
    Extract-7volumes 37 G and 46 G, old and new).
12. **The rest as written**: R2 (`RAR5Parameters` in `ContainerFormats.swift`), R3, R4, R5, R7 (type docs, the DocC
    "RAR" topic, `PACKAGES.md`); §4 item 3 (`DecompressionFormat.lzma2(dictionarySize:sizeHint:)` over `XZDecoder`'s
    chunk loop, with `LZMAProperties.lzma2DictionarySize(_:)`; Native7z can drop its synthesized xz header: a proposal
    to its owner) and item 7 (`ZstdDecoder`: `precondition` on its limit, `windowCapacity` `package`, its conformance
    in `Transforms.swift`, `@inlinable`).

Measured (instructions; BytesCompression's `decoder-shape-old` → `decoder-shape-new`, NativeRar's in its RESULTS.md):
RAR5 rows unchanged (Braid 208 M and 212 M, sg2 36 G and 37 G, VTK 8.425 G → 8.426 G and 8.870 G → 8.871 G, zeros 2.114 G and 3.255 G);
`Allocations:RAR5_decode_Braid` 0 mallocs, 0 syscalls.

### The AGENTS.md rule (final text)

- **Decoders share one shape** (`Writeups/Decompressor-Design-Plan-2026-12-10.md`, "Decisions after review"): limits
  at `init` (`maximumWindowSize`/`maximumDictionarySize`; a negative one is a `precondition`; exceeding one throws
  `.limitExceeded` before allocating); per-stream parameters in `reset(…)`, whose `reset()` repeats the last and
  allocates nothing; `decompress(_:into:) -> TransformProgress` and `ByteTransform` + `ResettableByteTransform`. A call
  given input or room makes progress unless it returns `.needsInput` with fewer than `maximumUnitByteCount` bytes
  unconsumed (drivers keep no stall counters). The input's end comes as `.finish` (then `.finished`, `.needsOutput`, or
  `.insufficientData`, never `.needsInput`); formats that end themselves (RAR5, raw LZMA2) return `.finished` without
  it. A size the container states is exact: past it `.mismatch`, never `.limitExceeded`; a size hint only sizes memory.
  Where a decoder has `releaseMemory()`, decoding throws `.invalidValue` until the next reset with parameters. New
  decoders owning memory are `~Copyable` and `@unchecked Sendable`. `BytesError` cases as their docs define them,
  `- Throws:` on every public call, public decoders in the DocC catalog. Containers reach decoders through
  `Decompressor`/`DecompressionFormat` and `ContainerFormats.swift`'s mappings (RAR5 through `RAR5Decoder` and
  `RAR5Parameters`). Changes to entry points are checked by instruction counts; hot loops don't change for the shape.
