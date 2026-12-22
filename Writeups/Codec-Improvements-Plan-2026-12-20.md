# Bytes and BytesCompression improvements (plan, 2026-12-20)

The user asked for `Open-Work-2026-12-20.md` items 1, 2, 3, 4, 5, 8, 9, 10 and the smaller leads for Bytes and
BytesCompression: planned, reviewed, executed, then checked off there. Research (three read-only agents, 2026-12-20)
corrected some of the open-work list's facts; they're folded in below. BytesCrypto's items (table rows 11–17 and the
crypto leads) are out of scope, matching the rows chosen. Machine: M3 Ultra (`sysctl` before recording).

## Rules for every item

- Measure before and after: a named baseline per item (`ci-ITEM-before`/`-after`), `Tools/bench-table`, numbers in
  the package's `RESULTS.md` under a dated heading. While other agents build, judge by instructions, mallocs, syscalls,
  and codegen; wall-time claims wait for the quiet pass at the end (one interleaved run, nothing else running).
- Codegen: a `codegen-gates.tsv` row for each new or restructured hot loop; `Tools/calls --callee swift_allocObject` on
  new hot code; zero-malloc thresholds stay zero.
- Tests per AGENTS.md "Tests that catch what others missed" (differential against the reference library, every cut,
  trickled input with a time limit, short after long, every size around each threshold); bulk sweeps in `.bulk`
  suites; concurrency tests `.ownThreads(timeLimit:)`, no real-time delays.
- Each agent builds with its own `--scratch-path` (`.build-ci-NAME`, removed when done), `-j 8`, test workers ≤ 8;
  formats only the files it changed; doesn't touch `Bytes/Sources/Bytes/CRC32.swift`'s uncommitted `updateRegister`
  work (another experiment's) beyond item 3's function.
- Code review: a separate read-only reviewer gets the changed files and the reason (not the author's conclusions) for
  every item marked **review**; each finding is confirmed by a probe, fixed or rejected with a reason.

## Waves

At most three build-heavy agents at once. Bytes changes rebuild every package, so they go first and stay small.

| Status | Wave | Agent | Items | Files |
|---|---|---|---|---|
| [x] | 0 | Bytes (alone) | #3, C5, SE-0524 cleanup | `CRC32.swift` (`_hardwareUpdate` only), `BytesWriter.swift`, `GroupShuffle.swift`, `BytesReader.swift` |
| [x] adopted for one-shot q1 (2026-12-21) | 1 | Brotli encoder | #1 | `BrotliEncoder.swift`, new `BrotliFragmentEncoder.swift`, `HuffmanCodeBuilder.swift` |
| [x] | 1 | Brotli decoder | #9, C4, R10b | `BrotliStream.swift`, `BrotliDecoder.swift`, `Brotli.swift` (its only owner), the shared MTF |
| [x] two-symbol entries not probed | 2 | bzip2 | #8 | `BZip2Decoder.swift` (and StuffIt's MTF callers' benchmarks) |
| [x] not adopted; encoder probe not attempted | 2 | LZBITMAP | #10, encoder probe | `LZBitmapDecoder.swift`, `LZBitmapEncoder.swift` |
| [x] #4 designed, not built | 2 | Stream source | R10a, lock contention, #2, #4 | `ParallelStreamSource.swift`, `StreamSources.swift`, `LZ4FrameDecoder.swift`, new `LZ4Frames.swift` |
| [x] copy declined; C6 needs its own plan | 3 | Scheduler | signal after unlock, concurrent encoder copy, #5 candidates, C6 decision | `ParallelScheduler.swift`, `ParallelDeflate.swift`, `ParallelBrotli.swift` |
| [x] #5 chosen (v1: park); [x] the other items' quiet wall times (2026-12-21, `BytesCompression/RESULTS.md`; bzip2 and the Brotli decoder against loaded baselines, not interleaved) | 4 | — (quiet pass) | #5's policy chosen; every item's wall time in one interleaved run | — |

Outcomes, item by item, are in `Open-Work-2026-12-20.md` ("Status of the 2026-12-20 round") and in
`BytesCompression/RESULTS.md` and `Bytes/Benchmarks/RESULTS.md` under 2026-12-20.

Checked on 2026-12-21 (`Open-Work-2026-12-20.md`, "Findings from checking the plans"):
- **#1** was adopted past decision 3: no size meets its ≤ 1% bar, and the user chose option (A). On JSON of 512 B – 8 KB
  the output is 20–28% larger than the engine's, not "up to 19%".
- **#1's engine** stores every meta-block of 300 bytes or less, which still affects streams and qualities 2–9: a new
  item (finding 3).
- **#2** reaches 1.96× at 32 MiB on a quiet machine, just under its 2× target.
- **#5**'s chosen policy is about 5% slower than v2 and v3 on one row (deflate 1, Main.js, 32 lanes, sync).
- **#10** was declined on instruction counts; its cycles weren't measured.

Shared files (`codegen-gates.tsv`, `RESULTS.md`, `Thresholds/`): read immediately before each edit. Wave 0 lands
alone (Bytes stays read-only afterwards, per AGENTS.md); every BytesCompression "before" baseline is taken after it,
so C5's effect on Brotli and inflate isn't mixed into later items.

## Decisions after review (2026-12-20)

An adversarial review found 2 blockers and 13 should-fixes; all accepted. These override the item text below.

1. **#1 window bits**: Google's q0/q1 header is `max(lgwin, 18)` while it splits input at `1 << lgwin`, so a fragment
   block at 16 bits can emit distances past a 16-bit window: invalid streams. The fragment path runs only when the
   configured window is ≥ 18 bits (a caller's smaller window is a memory limit, not overridden).
2. **#1 scope**: fragment meta-blocks inside engine streams would desynchronize the decoder's last-distance ring. The
   fragment path runs only for whole-input calls: `compressAll`, or a stream whose entire input arrives in the call
   that finishes it with nothing emitted before. Every other stream keeps the engine.
3. **#1 threshold**: a static byte threshold chosen offline, each sample's output ≤ 1% larger than today's q1 (per
   sample, not aggregate). If no size meets it, adopt nothing and record option (A)'s numbers for the user. Identity
   tests reach the fragment encoder through a `package` entry, independent of the threshold.
4. **#1 buffers**: command, literal, and hash buffers sized to the input and grown, capped by the threshold; the staging
   bound for Google's whole-call uncompressed rewind (≤ 2·(1 << lgwin) + 503 bytes, but capped by the threshold) is
   stated in the code. No 1.2 MB allocation on the new-coder 64 B row.
5. **#1 Huffman builder**: no second builder. Google's tie-break and retry (needed for identity) become a mode of
   `HuffmanCodeBuilder`; one tree writer (`StoreHuffmanTree`/`DecideOverRleUse`). If the engine adopts the shared
   writer, measure its ratio change.
6. **#3 constants**: `crc32x(0, pmull(a, K))` needs `K = x^(8m − 33) mod P`, bit-reflected, low lane (probe: 80/80;
   `x^(8m)` and `x^(8m − 32)` 0/80). Derived in the test from `CRC32.multiply`, m = 16…160 step 8. The 0–23-byte tail
   goes at the start of chain A. The crossover probe also tries a 4-accumulator 64-byte fold on `CarrylessFold` with the
   threshold lowered to 64; the faster wins.
7. **#9 C4 invariant** covers every index the fast loop uses: block types < NTYPES, context-map values < NTREES (after
   inverse MTF), unused tree slots never read or pointing at a valid table, the trivial table on overrun. Debug asserts
   at the decode site; ASan over a random-corrupt corpus.
8. **#9(e) padded tail** only when the input is final (an overrun is truncation, thrown); the pad is decoder-owned, no
   malloc.
9. **#9(b) inverse MTF**: no second copy. `BZip2Stream.moveToFront` (shared with StuffIt) is lifted into one shared
   type that Brotli adopts in wave 1; the bzip2 agent changes that type in wave 2 and re-measures Brotli and StuffIt.
10. **#2 walk** in the producer, as zstd's is, deciding per frame: a linked or dictionary frame becomes in-order inline
    units. Handle stored blocks, verify the header checksum byte, check the content size against decoded bytes at
    frame end, keep per-frame boundaries for the content XXH32 (frames end mid-pool-block). Gate on actual block
    sizes, grouping small blocks into units; slots sized from the frame's `blockMaximum` plus wild-copy slack. Legacy
    frames stay in order (stated).
11. **#2 measurement**: fixtures with 256 KiB–1 MiB blocks so allocation rows are flat; estimate the serial XXH32
    ceiling before setting the target; the benchmark gets its fixture from the `lz4` CLI or an LZ4F binding;
    `lz4 -d` is single-threaded (no like-for-like parallel reference).
12. **#4 full set**: a new shared primitive. Prototyped in BytesCompressionAsync (Bytes is read-only during the waves),
    shaped to move into BytesAsync afterwards with `ParallelBlockDecoder` as its second user. It keeps
    `forEachClaimed`'s property (workers keep claiming after cancellation); jobs and results carry the generation so a
    stopped stream's late result is dropped; its typed-throws error type and how cancelling the owner wakes parked
    workers are specified before code.
13. **Concurrent encoder copy** is gated like C6: profile the delivery copy's share at level 1, 24/32 lanes, first. It
    is decided before R7's variants are rebuilt (it changes what `delivered` means); the checksum combines at claim
    time, in order; slot reuse waits on per-slot copy completion.
14. **#5 decision rule**: every variant in one binary behind a `package` switch read once per call, so runs interleave;
    decided by cpuTotal and syscalls first, then wall within 2% p50 over three interleaved rounds.
15. **SE-0524 sites** are vectorized hot loops: `Tools/loops --require vector128` on both and the `forEach(Byte3/Byte6…)`
    rows before and after.
16. Multi-threaded rows (stream source, Pipeline, scheduler) are judged by mallocs, syscalls, and codegen until the
    quiet pass; stress tests perturb through hooks or yields, never sleeps; R10b uses `CodecWorkspace`/`RawStorage`;
    C5's gate also covers Brotli's command loop and names an inflate pattern.

## Items

### #1 Brotli quality 1: port Google's two-pass fragment encoder (review)

Google's q1 is `compress_fragment_two_pass.c` (`BrotliCompressFragmentTwoPass`); q0 is `compress_fragment.c`. Today q1
runs the shared `BrotliEngine` and costs ~2× Google's instructions at every size (JSON 1.6 KB 150 K vs 70 K; dickens
602 M vs 292 M), but its output is 1–6% smaller (a 4 MB window against Google's fragments, which reach 256 KB−16 back
within a block and keep nothing across them), and x-ray is faster in time (21 vs 27 ms). Profile at 1.6 KB: 28% Huffman
code building over the full 704-symbol alphabet.

- Port the two-pass path (~600–800 lines): `CreateCommands` (hash table sized to the input, 2^8–2^17, zeroed per
  call), `StoreCommands`, `BuildAndStoreCommandPrefixCode`, `ShouldCompress`, the uncompressed fallbacks, and the tree
  builders from `entropy_encode.c`/`brotli_bit_stream.c` (`BrotliCreateHuffmanTree` with its tie-break and retry,
  `ConvertBitDepthsToSymbols`, `StoreHuffmanTree` with `DecideOverRleUse`, `BuildAndStoreHuffmanTreeFast`) written
  once as `BrotliHuffmanTree` (its second user: the ratio work at q4+). Buffers allocated at init or first q1 use; no
  malloc per call. MIT notice for the port. Reference source: brotli v1.2.1, fetched to
  `~/Scratch/codec-improvements.noindex/brotli/src/brotli-1.2.1/`; add the tarball to `Tools/test-data`'s
  `c-references` set so it's pinned.
- **Decision (B), adaptive**: the fragment path where it wins, the current engine elsewhere. Rule to measure: one-shot
  inputs (and streamed meta-blocks) up to a threshold chosen on JSON 1.6/119 KB, Main.css, Main.js, and the large rows,
  such that output grows ≤ 1% against today's q1 and instructions fall. `ParallelBrotli` keeps the engine (its lanes
  prime history). Option (A), the fragment path for all q1 (2× fewer instructions, output 1–6% larger, x-ray slower),
  is recorded with its numbers for the user to choose later.
- Oracle: byte-identical output to Google's q1 on one-shot input processed as Google does (blocks of `1 << lgwin`,
  128 KB meta-blocks, the final empty meta-block; same window bits). Streamed output: round trip only.
- Measure: `Brotli encode q1 *`, `BrotliEncoder quality 1` reused/new 64 B, `Allocations:Brotli_encode_q1*` (stays 0;
  add a one-shot row if missing), `Pipeline brotli 1 *`. Targets: JSON 1.6 KB ≤ 70 K instructions, reused 64 B stream
  32 K → < 10 K, JSON 119 KB ≤ 2.0 M; `RatioReport` sizes.
- Tests: identity on empty, 1, 2–8, 255–257 B, every 2^k ± 1 table threshold, 2^17 + 16, input ending where an 8-byte
  load ends, random data (stored and "bigger than uncompressed" paths), one-byte runs, inputs past `1 << lgwin` at
  lgwin 16/18; the existing flush and position-wrap tests at q1; corpus identity in bulk.
- Gate: `createCommands`-matching loop `--forbid blr`, no `swift_allocObject`; bit-writer loops scalar (say why).

### #9 Brotli small-input decode, with C4 and R10b (review for C4)

Today: q5 JSON 1.6 KB 55 K vs Google's 45 K instructions; q11 67 K vs 50 K; q5 119 KB 18% behind in time (the
open-work line's 5–6% was stale); reused 64 B stream 26 K, new 44 K. Google's rows include its state allocation, so the
steady gap is larger.

- Profile first (a probe decoding the 1.6 KB q5/q11 files and a 64 B stream in a loop, `Tools/profile`), then in order,
  each kept only if it pays: (a) single-symbol and tiny trees filled with vector stores rather than 256-entry scalar
  loops, vector replicate steps; (b) `finishContextMap`'s inverse move-to-front with 16-byte vector shifts, initialized
  only up to the highest value used; (e) the fast command loop running to the end of short streams (a zero-padded copy
  of the last < 48 input bytes, overrun checked after, as the slow path does; revisit the 4096-byte re-entry bound);
  (c) the trivial-tree check and context-map clears on `ByteLanes`; (f) whatever `Tools/calls` finds on `run` and
  `readCompressedHeader` (retain, outlined copy, `_checkIndex`, unspecialized `HuffmanTable.build` closures).
- C4: unchecked arena loads in `BrotliPrefixCodes.decode` (pointer taken once per `decodeCommandsFast` call), justified
  by the invariant every offset from `read` satisfies (`offset + maximumTableSize(alphabet) <= arena.count`, entries
  inside their own table), with a debug `assert` in `read`. Kept only if the large rows gain ≥ 1%. New unsafe code in a
  hot loop: review, and one Address Sanitizer run of the corrupt-stream tests.
- R10b: `BrotliDecoder` creation's 13 mallocs carved from one allocation; gate with `Allocations:Brotli_decode` and the
  new-coder 64 B row.
- Measure: `Brotli decode q(5|11) *` (all rows: no regression on the large ones), `BrotliDecoder` reused/new,
  `Allocations:Brotli_decode*`, `TLS + brotli receive`. Targets: q5 1.6 KB ≤ 45 K, q11 ≤ 50 K, reused 64 B < 12 K, 119
  KB no worse.
- Tests: simple codes of 1–4 symbols (both 4-symbol shapes), complex codes with longest code 1–15, context maps with
  and without MTF, the RLE maximum, values to 255, 256 block types, input ending at the fast loop's margin and at every
  cut, trickled with a time limit, short after long on a reused decoder, `MallocScribble`; corpus q5/q11 one-shot and
  streamed 4 KB/64 KB in bulk; random corrupt streams must throw.
- Gates: `finishContextMap` and the table fills `--require vector128`; `decodeCommandsFast` `--forbid blr`.

### #3 CRC-32 under 256 B (Bytes)

Below `foldThreshold` (256 B) `_hardwareUpdate` runs one `crc32x` chain. For 64 ≤ n < 256: three interleaved chains
over equal thirds (L = 8·⌊n/24⌋), merged by multiplying the first two by x^(8·2L) and x^(8·L) with `pmull` and reducing
with `crc32x`, then the 0–23-byte tail. Constants as a literal table (no lazy global), checked by a test that derives
them. Crossover measured (64 vs 96 B). Not in Portable builds.

- Measure: new rows "CRC-32 checksum(_:), 64/128/200/255 B" (×N per iteration). Target ~2× at 128–255 B. Gate:
  `CRC32\._hardwareUpdate\(` requires `crc32x,pmull`.
- Tests: every length 0–600 at starts 0–16 from several registers against `tableChecksum` and the bitwise reference;
  64, 96, 255, 256 ± 1; continued registers split at every cut.
- Honest note for RESULTS: ~10 ns per small file end to end.

### C5 `copyShortMatch` without divisions (Bytes)

`BytesWriter.swift` computes `16 % d` and `32 % d` for matches over 32 B at distance 1–15. Extend `_shortMatchIndices`
(a `StaticString` literal) with the step and start per distance. Gate: inflate's fast loop `--forbid udiv`. Tests: the
existing sweeps (every distance × counts 1–300, varied filler). Expect < 1% overall; recorded as such.

### SE-0524 cleanup (Bytes)

The two remaining `withUnsafeTemporaryAllocation` sites (`GroupShuffle.swift`, `BytesReader.swift`) move to
`withTemporaryAllocation(of:capacity:)` over `OutputSpan`, a safety cleanup (19–26 vs 23–30 instructions per call,
measured once). The rest of the Swift-features lead is declined below.

### #8 bzip2 move-to-front and Huffman (review)

x-ray: 24.3 cycles/B, 75.3 instructions/B, 34% of issued work discarded; 59% of symbols past MTF index 15; indices past
31 move 16 B at a time in a loop whose data-dependent exit mispredicts. Probe in a scratch harness first, judged by
cycles (`Tools/counters`):

- (a) a fixed-shape move for index ≥ 32 (all 15 blocks above the front register: load, `ext`, select against a
  block-index splat, store; or two tiers, 4 blocks below 96, then 15), list kept in memory (the 4-register version
  spilled before);
- (b) two-symbol primary entries (10-bit, both symbols and total length) to shorten the lookup→shift chain, with
  `BZip2SymbolState` kept in registers (two symbols per refill cost +20% before).

`BZip2Stream.moveToFront` is shared with StuffIt Arsenic, Cyanide, Iron: re-measure their rows and run their tests, or
give bzip2 its own variant. Target x-ray toward 16 cycles/B, no regression on dickens or JSON. Gate:
`decodeSymbols` requires `tbl`, forbids `bl`/`blr`. Tests: existing suites; a crafted stream using every MTF index
0–255 repeatedly; libbz2 differential on the corpus; streaming a byte at a time.

### #10 LZBITMAP runs, and the encoder probe (review)

mozilla 64 KB: 2.70 vs Compression's 1.99 instructions/B; x-ray 7–16% slower. Only an all-copy 16-group block at one
period takes the fast copy today. In `resolveGroups`, mark copy groups continuing the previous group's period; in
`emitGroups`, copy runs of ≥ N such groups (in or across blocks) with 16-byte (period ≥ 16) or 8-byte moves, keeping
the room, period ≥ 8, and within-written checks. Target mozilla 64 KB < 1.1× Compression's instructions, x-ray parity,
no loss on dickens/samba/xml. Gate: `emitGroups` requires `vector128,tbl`, forbids `bl`. Tests: Compression
differential at 64 KB and whole, runs straddling every block offset, periods 8–17, runs ending at chunk and output
ends, every cut, capacity sweeps.

Then, time permitting, a probe of evaluating two encoder groups speculatively (IPC ~3 loop); adopted only on a measured
gain. Compatibility note for RESULTS: the decoder rejects 0x0C streams (level 0's variant).

### Stream source: R10a, lock contention, #2, #4 (review each but R10a)

- R10a: split `ParallelStreamSource.decode(_:)` into one async function per plan so each task frame fits the first
  slab (−1–2 mallocs per decoder task). Check with `Allocations:Stream_*`.
- Lock contention: re-attribute the remaining `results` lock round trips (`Tools/syscalls --callers` on zstd 32 MiB;
  363 lock syscalls after R2) and cut those per unit (`copyAssigned`, `publish`, `count`/`wrote`, `blockBuffer`) within
  the R2 review's constraints (a deferred write counted before any await; `trickledConsumerWithTheFewestBuffers`).
- #2 `.lz4` in parallel: `Plan.lz4`, `LZ4FrameIndex.locate` walking block headers through the read window or the
  mapping; units are blocks; parallel only when every frame walked is independent, has no dictionary, and blocks ≥ 64
  KiB (the CLI default writes independent 4 MiB blocks); anything irregular decodes in order. Each decoder checks its
  block checksum; the content checksum (XXH32, in order) is hashed by whoever pushes full blocks, outside the lock,
  compared before `queue.close()`. Slots carry the wild-copy slack. Rows `Stream source lz4 8/32 MiB: parallel/in
  order`, thresholds `Allocations:Stream_lz4_parallel_*`. Target ≥ 2× in-order wall at 32 MiB with the checksum
  (XXH32 is the ceiling: check with `Tools/profile`); like-for-like against `lz4 -d` (check `-T0`).
- #4 R3 in two steps. (i) R3-lite: a reusable resources object (slots, read storage, buffer pool, codecs per format)
  passed to `make`, tasks still per stream. (ii) Then the full set: `withStreamDecoders(decoders:budget:) { set in … }`,
  workers in a discarding group inside the scope taking unit jobs, one stream at a time, a generation number and a
  quiesce event so `run()` returns only when every worker released its slots; stopping a stream doesn't cancel the
  set; one set per `Stage` type; slots grow on demand. Allocations rows hold a set across iterations. Target ~0–5
  mallocs per stream after the first. Step (ii) proceeds only if its design passes review. Tests: back-to-back
  streams of different formats and sizes, A stopped then B, A failing then B, owner cancelled while workers park,
  trickled consumer with the fewest buffers on the second stream, nothing outliving the scope.

### Scheduler: signal after unlock, concurrent encoder copy, #5, C6 (review)

- Signal after unlock: collect worker indices under the lock, `signal()` after it (a semaphore keeps the signal).
- Concurrent encoder copy: as `InflateDelivery` does, assign output offsets in order under the lock and copy outside
  it concurrently, marking completion under the lock; slot reuse and `wake` key on copy completion. Expected to pay
  only at level 1 with many lanes; kept on measurement. Tests: output too small mid-copy, stop mid-copy, jittered
  stress, poisoned slot buffers.
- #5: the existing probe (`~/Scratch/malloc-round.noindex/impl-compression/evidence/r7-wait-strategies.patch`: v0
  today, v1 park at once, v2 atomic hint then park) rebuilt on the current tree, plus v3 (one `deliverReady` to help,
  then park). The atomic hint keeps the earlier review's constraints. Chosen in the quiet pass by cpuTotal and wall at
  8, 24, 32 lanes (deflate 1/6, Brotli q1/q5, sync and task group, the Pipeline row); syscalls and `swtch_pri`
  (`Tools/syscalls --callers`) confirm. Target: CPU down, wall not worse anywhere.
- C6: profile the lanes' idle share on the Pipeline parallel deflate row; build the overlap only if it's large,
  otherwise record the number and decline.

## Declined, with the reason (recorded in RESULTS when the work lands)

- `HuffmanTable.build` scratch zeroing (A4): ~20 cycles per build (< 1%); the counting sort writes out of order (no
  `OutputSpan`), and 1,440 B is past the stack limit.
- CRC-64 lanes and XXH64 on small inputs (D1-4): ~0.3% of xz decode; XXH64 is off by default in zstd.
- Cyanide/Iron `step` inlining: measured 2026-12-12 (+4.5% instructions for Cyanide, nothing for Iron).
- StuffIt trickled input: linear (~20× per byte, two workspace copies per trial call), no driver feeds bytes singly;
  the fix (an undo journal) is new unsafe state for no real caller.
- LZ4/LZFSE branch-free candidate evaluation: the encoder's parse is already 1.00–1.09× Compression on x-ray; the
  byte-identical-output requirement limits what can change.
- LZBITMAP encoder levels 0/1 and fast encode: a transcription feature, not performance; no client needs them.
- Swift features as performance work: borrow accessors (the one measured copy trap was already removed), `Ref`/
  `MutableRef` (no numbers), `@specialized` (no unspecialized copies left after `@export(implementation)`); all five
  compile on Swift 6.4.4 and stay available for code that needs them.
