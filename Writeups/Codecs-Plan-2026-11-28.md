# Stronger compression levels, and more encoders (planned on 2026-11-28; not started)

What's left of a larger plan whose cryptography and small items were built (`../LESSONS.md` and `../Bytes/Benchmarks/RESULTS.md`, 2026-11-28 and later; the whole plan is in git's history). An adversarial review had it revised; what it found for these parts is below. Line numbers are of that day, and the DEFLATE encoder has changed
since (`../BytesCompression/RESULTS.md`, 2026-12-31). Brotli level 5 and up, DEFLATE, and their speed against libdeflate and Google are in `Comparisons-Plan-2026-12-30.md` (I9).

## Where the encoders stop

- **Brotli, q1–9** (`BrotliEncoder.swift:53–55`; `ParallelBrotli.swift:50–52`). Matcher qualities follow Google's hasher
  shapes; lazy from q3; one block type per category, NPOSTFIX/NDIRECT 0, LSB6 context, one literal and one distance
  tree, no static-dictionary matches, no block splitting, context modeling, histogram optimization, or clustering. The
  decoder handles all of those. q9 is 1.6× faster than Google's.
- **zstd, levels 1–4** (`ZstdEncoder.swift:64–89`): fast and dfast with libzstd's parameters for inputs over 256 KB
  only; byte-for-byte libzstd's frames with those parameters (the test oracle, `ZstdEncoderTests`, `searchLog` fixed at
  1). `Strategy` is a public enum of two cases; `Parameters` has `targetLength` but no `searchLog`. libzstd 1.6.0's
  levels come from four size tiers (`clevels.h`: > 256 KB, ≤ 256 KB, ≤ 128 KB, ≤ 16 KB), so level 4 already differs from
  `ZSTD_compress(…, 4)` on small inputs (greedy there).
- **DEFLATE, levels 0–9** (`DeflateEncoder.swift:69–72`; libdeflate's parameters, hash chains, its block-split
  heuristic). No binary-tree match finder, no near-optimal parser (libdeflate's 10–12). The `Deflate.swift:49` doc
  already says "0 through 12".

## Measured before planning (2026-11-28, M1 Max; `RatioReport`)

| File | Brotli q1 Bytes/Google | q5 | q9 | Google q11 |
|---|---|---|---|---|
| dickens | 3.82 / 4.04 M (−5.5%) | 3.59 / 3.38 M (+6.1%) | 3.34 / 3.11 M (+7.4%) | 2.85 M |
| xml | 731 / 764 K (−4.4%) | 553 / 521 K (+6.2%) | 517 / 479 K (+7.8%) | 430 K |
| x-ray | 6.64 / 6.69 M | 5.63 / 5.50 M (+2.3%) | 5.31 / 5.35 M (−0.8%) | 4.69 M |
| samba | 5.26 / 5.57 M | 4.63 / 4.46 M (+3.7%) | 4.37 / 4.20 M (+4.1%) | 3.82 M |
| Main.js | 842 / 893 K | 693 / 672 K (+3.1%) | 647 / 621 K (+4.3%) | 560 K |

DEFLATE: level 1 the same size as libdeflate's on every file (likely identical); levels 6 and 9 within 0.1% but not
identical (dickens L6 3,857,566 against 3,859,436). libdeflate 12 is 3.4–4.0% below its 9.

## What the review found

- zstd's levels come from four size tiers; level 4 already differs on small inputs; identity needs the hash-chain finder (windows ≤ 14), the pre-splitter's levels, the post-block splitter (btopt+, windowLog ≥ 17), btultra2's pre-pass, `minMatch` 3 (levels 18–19)
- Google's Brotli: greedy block splitting and histogram optimization from q4, context modeling from q5, clustering/HQ splitting/NPOSTFIX search only in q10–11's metablock builder; q0–1 fragment compressors
- DEFLATE 10–12 has no fallback; no identity test at 1–9
- xz filters: ARM64's comment, held-back tail bytes, delta's per-filter allocation, BCJ start offset

## Decisions

Reference sources (brotli 1.2.1, zstd 1.6.0, libdeflate 1.26, xz 5.8.1) are read for porting and never built into a product; a port carries its license notice. Each part: a baseline first, interim gates by instructions, speed gates in one idle run with old and new in turn, zero-malloc thresholds for new rows, and worst inputs (zeros, period 3, window + 1)
under instruction bounds.

- **zstd, by strategy**. Order: greedy, lazy, lazy2 with the row match finder and the hash-chain finder for
  windows ≤ 14 (`ZSTD_rowMatchFinderUsed`), btlazy2, btopt, btultra, btultra2 (with its first-block pre-pass); the
  pre-splitter's split levels and the post-block splitter (btopt and up, windowLog ≥ 17) alongside. Levels follow
  libzstd's four size tiers for every level, 1–4 included (fixing small inputs), once the tier's strategy exists;
  `Parameters` gains `searchLog` and `minimumMatchLength` 3; `Strategy` gains the cases; levels 20–22 run as 19
  (documented). Oracle: byte-identity with `ZSTD_compress2` given the same parameters, per strategy, one-shot and
  streaming (extDict variants for streaming). Fallback: a strategy that can't reach identity ships only with its ratio
  within 0.5% of libzstd's on the same parameters and its speed at least libzstd's; otherwise the levels whose tier
  names it run the highest strategy that's done (documented, a test pins it).
- **DEFLATE 10–12**: libdeflate's `bt_matchfinder` and near-optimal parser (match cache, cost passes). Oracle: sizes
  within 0.5% of libdeflate's at 10, 11, 12 on the corpus, decoded by zlib and ours (identity isn't available: 6 and 9
  already differ in size); speed at least libdeflate's. Fallback: if a level misses either gate, it stays clamped to the
  highest level that passed, documented and pinned by a test. An identity test for level 1 against libdeflate added.
- **Brotli, Google's design**, each step measured and kept only if it pays:
  (a) q4+: greedy block splitting (`BrotliBuildMetaBlockGreedy`) and histogram optimization (`BrotliOptimizeHistograms`,
  RLE-friendly counts);
  (b) q5+: literal context modeling (`DecideOverLiteralContextModeling`);
  (c) static-dictionary search in the matchers, with the encoder's lookup tables generated from the dictionary the
  decoder has and checked in (with their generator), and ParallelBrotli's lanes computing the dictionary distance limit
  from the absolute stream position (a test with dictionary matches across chunk boundaries);
  (d) q10–11: the binary-tree hasher (H10), Zopfli-style shortest path, and `BrotliBuildMetaBlock` (clustering, HQ
  splitting, NPOSTFIX/NDIRECT search).
  Targets: q1–3 at least Google's ratio (q1 already is) and speed; q4–9 within 2% of Google's size at each quality, no
  slower than Google's at q5 and q9; q10–11 within 2% of Google's size and no slower. (q1's fragment
  compressor was ported on 2026-12-21.)
- **Streaming `ParallelBrotliEncoder`**: ParallelDeflate's round loop, history of the window size, header once, the final
  empty meta-block on `.finish`, positions and the dictionary limit from the stream's start, `ResettableByteTransform`,
  `package`; round trips through Google's decoder at every split.
- **Features no client asks for, last, each independent**: xz BCJ and delta filters (Native7z's `Filter` moved into
  BytesCompression: the ARM64 comment fixed to ±512 MiB, delta's history without a per-filter allocation, BCJ's start
  offset property, unconverted tail bytes held back in the streaming decoder, chains of up to three; `xz --x86/--arm64/
  --delta` fixtures); zstd dictionary decoding (`ZstdDecoder(dictionary:)`, raw and formatted, `zstd --train` fixtures); an LZ4
  encoder (block and frame, `lz4` CLI); a bzip2 encoder (`bzip2`/libbz2); an LZMA/xz encoder (liblzma). Parallel Brotli
  decoding: impossible, recorded.

## Order

Zstandard by strategy; DEFLATE 10 to 12; Brotli's steps (a) to (d); the streaming parallel encoder; the rest, each on its own, if somebody asks.
