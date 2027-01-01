# BytesCompression performance log

Medians (p50) from `swift package --disable-sandbox benchmark`, M1 Max, macOS 27.2, Swift 6.4 (Xcode 27.3). Baselines
are in `.benchmarkBaselines/`; compare any two with `../Tools/bench-table . --metric 'Instructions|Malloc' A B`.
Until 2026-11-23 this was the `BytesCompression` module of the Bytes package: its history is in
`../Bytes/Benchmarks/RESULTS.md` (and `../Bytes/OPTIMIZATION.md`), and the per-format records moved here with it
(`Benchmarks/RESULTS-zstd-encoder.md`, `RESULTS-bzip2.md`, `RESULTS-lz4-lzfse.md`, `RESULTS-lzbitmap.md`,
`RESULTS-lzraven.md`, `LZRAVEN-FORMAT.md`). The `CompressionBenchmarks` baselines saved in Bytes before the move are
here too (`.benchmarkBaselines/CompressionBenchmarks/`), under their old names.

## 2027-01-01: `.xz` blocks and lzip members written as they're decoded, in no order (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 12 to 25, other agents building)

`ParallelStreamSource` hands out a stream in order, so each block waits in a slot of its whole size until those before it are written. With `xz -9`'s blocks of 192 MiB ten such slots are more than the 2 GiB allowed: 8 decoded, then 2. A file doesn't need its bytes in order.
`UnorderedStreamSource` decodes each block through its decoder's window (`XZDecoder.reset(block:)`; `LzipDecoder` for members) into pieces of 8 MiB and hands out each as it's done, with its place; `CompressedFile.extract` writes it there (`FileOutput.write(_:at:)`).
`unwrap extract -q`, one file of 2,000,000,000 bytes (Xcode's platforms and toolchain as one tar, its start changed so that it's a file), 5 rounds in turn, least wall time, CPU time, and most memory:

| File | | Before | Now | 7-Zip 26.07 | `xz -T0`, `plzip` |
|---|---|--:|--:|--:|--:|
| `xz -9 -T0`: 10 blocks of 192 MiB, 227 MB | time | 2.15 s | **1.24 s** | 1.89 s | 2.48 s |
| | CPU time | 6.5 s | 6.6 s | 7.7 s | 11.2 s |
| | memory | 1,744 MiB | **848 MiB** | 2,144 MiB | 2,769 MiB |
| `xz -6 -T0`: 80 blocks of 24 MiB, 243 MB | time | 0.67 s | **0.56 s** | 0.76 s | 1.49 s |
| | CPU time | 7.3 s | 7.3 s | 8.6 s | 12.6 s |
| | memory | 985 MiB | **683 MiB** | 922 MiB | 1,987 MiB |
| `plzip -9`: 30 members of 64 MiB, 226 MB (3 rounds) | time | 0.90 s | **0.63 s** | can't open it | 1.72 s |
| | CPU time | 7.1 s | 7.1 s | | 19.5 s |
| | memory | 1,836 MiB | **1,337 MiB** | | 2,772 MiB |
| `xz -9 -T0`, the file not in memory (3 clones) | time | 2.19 s | **1.44 s** | | |

- **Every block has its decoder at once**: a decoder takes its dictionary, a quarter of it as room, a read buffer of 256 KiB, and a piece or two: about 90 MiB for `xz -9`, 20 for `xz -6`.
- **Pieces of 8 MiB are half of the gain.** With pieces of 1 MiB the 2 GB took 1.46 s with `xz -9`, and with `xz -6` 0.75, *longer* than in order (0.61). The time was in `close`. macOS gathers a file's writes in clusters of up to 8 MiB and starts each on its way to the disk once it's full, but it
  keeps track of 8 at most: pieces from more places than that are all left until the file is closed, 0.3 to 0.4 s for 2 GB, when nothing else is left to do. A piece that is a whole cluster goes at once (`probe/w.c`, one thread, 10 blocks in turn):

  | Written in | `pwrite`s | `close` |
  |---|--:|--:|
  | 1 MiB, from the file's start | 489 to 649 ms | 0 to 3 ms |
  | 1 MiB, from 10 places | 111 to 146 ms | 508 to 770 ms |
  | 4 MiB, from 10 places | 110 to 121 ms | 484 to 539 ms |
  | 8 MiB, from 10 places | 510 to 636 ms | 2 ms |
  | 16 or 32 MiB, from 10 places | 498 to 671 ms | 1 to 4 ms |

- **So blocks that don't start at a multiple of 8 MiB stay in order** wherever each decoder can hold one (`isSlower`): `xz -4`'s 12 MiB (0.49 s in order, 0.62 in pieces), `xz -1`'s 3 MiB (0.46, 0.66), and 25,000,000 bytes (0.69, 0.72). Where they can't all be held, in pieces is still better.
- **One writer is enough.** With pieces of 8 MiB it writes the 2 GB in 0.26 to 0.29 s, and 2 and 4 threads take as long (0.26 to 0.31), so decoders that write their own pieces would gain nothing.
- **The room in the window**: with the decoders' own 4 MiB, a dictionary of 64 MiB moves to the front 31 times a block, 16 bytes for each decoded (7.15 s of CPU time for 6.68). A quarter of the dictionary (16 MiB) is as good as half or all of it (6.60, 6.62).
- **Buffers beside one for each decoder**: 2, 4, 8, 16, and 32 took the same time with 32 decoders (0.50 to 0.52 s) and 668 to 908 MiB. An eighth of the decoders, 2 at least.
- What's left is the slowest block: 40 of the 227 MB are in one of `xz -9`'s ten, which no one can share (LZMA2 without a dictionary reset).
- **Failures**: the first damaged block's in the file, whichever fails first, and no file. It's named as in order but for about 1 damaged file in 1,000, which is called damaged in another way (`mismatch` for `insufficientData`): the two decoders check in another order. A damaged lzip file, and one whose trailing bytes look like a member's end, is decoded again in order, which decides; its progress counts the first try's bytes in both the bytes and the total.
- **What files claim** (found by a review the same day, with files made for it). A decoder's window is never larger than the budget counts for it: a member decodes to what its trailer says and no further (32 members of 3 MB in all, which said 8 MiB, decoded to 640 each, and named dictionaries of
  512 MiB, took 18.8 GB; 0.9 now), and each block's room is its own dictionary's, not the largest of any block's (a budget of 2 GiB was passed by half; 2,050 MiB now). A size that the stored bytes can't decode to (more than 8,192 times them: `LZMADecoder.maximumExpansion`) isn't a place to write at: such a file is
  decoded in order, which says what's wrong.
- **Where something is at the file's name already, the file is decoded in order**, at that speed. What's to be replaced goes when the first piece is written. In order that's after the first megabytes are known to be right; in no order it was whichever block came first, so a damaged file took the old one with it or didn't.
  Writing the new file beside the old one and moving it into place would keep both the speed and the old file, for the space of both. Not done: Disk has no such move for one entry.
- `cat`, `.tar.xz`, and verifying are as they were. Verifying already ran 16 blocks of 192 MiB at once (its budget is 3.1 GiB).
- **Mallocs**: 75 for 8 MiB in 16 blocks, 74 for 32 MiB in 64 (`Allocations:Stream_xz_pieces_*`): none for a block or a piece. As many as the source in order (74). `Stream source xz 32 MiB`, blocks of 512 KiB in memory: 22 ms in pieces, 33 in order on all cores, 208 on one.

Not done, measured or thought of:

- **An `AsyncSegmentBufferPool`**, a unit a segment (the first version): its turns are for consumers that take units in order. Here nobody who holds a buffer waits for another, and a plain `AsyncBufferPool` lends any buffer to any decoder: a few spare ones for all, not a few for each (16 MiB less a decoder).
- **Joining the pieces on both sides of a block's start**, so that blocks of any size go to the disk in whole clusters: the piece at a block's start would wait, in its buffer, until the block before it has ended. It would gain `xz -4`'s files about 0.1 s at most.
- **Writing from the window** (no piece buffers, no copy): the copy is 2 GB, about 0.1 s of CPU time over all decoders.

## 2027-01-01, later: Brotli qualities 6 to 9, tables as large as the stream needs, small decoding (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 10 to 60, other agents building: cycles of one core)

Qualities 6 to 9 on the finders and meta-blocks that 4 and 5 got earlier today. Against Google's brotli 1.2.1 at the same quality, window 22, one call, geometric means over 20 files ("before": 17 of them, without mozilla, nci, and webster):

| Quality | Size over Google's: before | after | Cycles over Google's: before | after | Size against the level below |
|---|--:|--:|--:|--:|--:|
| 3 | | −0.72% | | 0.90 | |
| 4 | | −1.15% | | 1.00 | −5.6% |
| 5 | | −0.66% | | 0.90 | −6.6% |
| 6 | +4.60% | **−0.54%** | 0.95 | 0.94 | −1.7% |
| 7 | +4.22% | **−0.47%** | 0.78 | 0.82 | −1.4% |
| 8 | +3.58% | **−0.40%** | 0.85 | 0.86 | −0.9% |
| 9 | +4.28% | **−0.28%** | 0.65 | 0.84 | −0.7% |

- **Files that aren't smaller than Google's**: sao (+0.4 to +0.5%), dickens (+0.3%, +0.7% at 9), webster (+0.2%, +0.6% at 9), CodeMirror.js (+0.1, +0.6, +0.8, +1.1% from 6 to 9), Main.html (+1 to +3 bytes), Three.js (+0.2 to +0.6% from 7 on), reymont (+0.2% at 9). None of the 17 files measured before is larger than our old one of its level.
- **Than the level below**: the 1.6 KB JSON at 6 (288 bytes for 286), Main.html at 7 (by 2 bytes), the 119 KB JSON at 9; x-ray and sao at 4 (as Google's 4 is, for the same 7-byte hash).
- **Files slower than Google's, for a mean under 1**: text and JavaScript at 7 to 9, and nci, by 1 to 19%, and the 119 KB JSON by 12 to 32%. Binaries and noise pay for them (x-ray, sao, random).
- **`DeepFinder`**: Google's buckets (32, 64, 128, 256) and last distances (4, 10, 10, 16), all tags of a bucket in one 64-bit mask (Bytes' `ByteBlock.gather`), rotated to the newest. **One loop over one mask**: a loop for each 16 tags took fewer instructions than Google's and a third more cycles on text,
  a misprediction at each group's end (dickens at 6: 88.9 to 78.0 cycles a byte).
- **The old bucket code is gone**, with its choice between tags and no tags by the last meta-block: `BrotliMatcher` is the one-entry parse of qualities 1 and 2, whose bytes and instructions are as they were or fewer (2: −1 to −7%).
- Looking ahead is taken at 115 points at 6 to 9 too: −0.15% in size.

**Tables as large as the stream needs** (`BrotliMatcher.Shape`): 4 entries a position at quality 5, 2 at 6 to 8, 1 at 9, from 64 buckets (4 at 9) to 2^15. Making an encoder, compressing 1 KB of JSON, and dropping it:

| Quality | Memory touched: this morning | after the first change | now | Cycles: this morning | | now | Google's | (used encoder) |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| 1 | 564 KB | | 48 KB | 39 K | | 20 K | 18 K | 16 K |
| 3 | 811 KB | 576 KB | 60 KB | 79 K | 52 K | 39 K | 34 K | 35 K |
| 4 | 427 KB | 706 KB | 192 KB | 75 K | 77 K | 65 K | 51 K | 53 K |
| 5 | 1,389 KB | 2,805 KB | 180 KB | 101 K | 119 K | 66 K | 61 K | 54 K |
| 6 | 1,698 KB | | 97 KB | 139 K | | 68 K | 62 K | 56 K |
| 9 | 10,406 KB | | under 200 KB | 369 K | | 80 K | 73 K | 69 K |

- malloc hands out 6 to 7.5 MB in all cases (the streaming window of 4.3 MB, commands, staging), of which a one-shot encoder touches what it writes. For a stream of megabytes the table is 2.6 MB at quality 5, 4 MB at 4, 5 and 10 MB at 6 and 7, 21 MB at 8 and 9 (10 MB before; Google's 17 and 34), with a window of 22 bits.
- A stream that isn't known to end gets a table for eight times what it has, 64 KB at least. When it outgrows that, positions move past the old ones and the parse inserts the window's history again: at most three times a stream. The shape is the stream's own, whatever table a used encoder has, so its bytes are a fresh one's.

**The suspected overrun of `maximumCompressedSize`**: not found. 328,000 outputs of inputs with many kinds of command, and 1,700 inputs built to keep their savings at the 300 bytes that the writer allowed for its codes' descriptions while those grow (every insert length's code, skewed literals, copies of 4 bytes from 16 KB back that
lose bits): the descriptions took about 100 bytes at that point, where more than 327 are needed. A command that adds a symbol saves more than the symbol's 3 bits. But nothing in the code said so: `writeMetablock` now compares the real size once the header is written, as the other writer does, and quality 3 no longer stores what would have shrunk by under 300 bytes.

**Decoding 1.6 KB of JSON**: 10.0 K cycles to 8.1 K at quality 5, 13.7 K to 11.5 K at 11 (alternating), 1.35 to 1.47 times Apple's before and 1.10 to 1.24 now, about level with Google's.

- **Where they go** (`Tools/profile`, after the first of the two steps below): half to the header (the code lengths 23%, building the tables 28% of all), 36% to the commands, 2 to 4% to dictionary words. Setup and the window are nothing: one call decodes into the caller's buffer.
- **Code lengths several to a refill, from a window in a register** (the bit buffer came `inout`, so each code waited for a store and a load), **without a branch for zeros**: a length's stores are made either way and kept only if it isn't 0. −9%.
- **The code-length code's own table filled by runs in bit-reversed order**, not by the general builder: −9%.
- Larger streams: 0 to −1% in instructions. What's left is `HuffmanTable.build` in Bytes: its codes are stepped one from the other (`next(after:)`, 5 or 6 cycles each), where reversing a counter (`rbit`) would let them overlap. Proposed there, not done: every codec uses it.

**Left**: cycles at 7 to 9 on text; streams at qualities 1 and 2 still store messages of under about 300 bytes that would shrink (found 2026-12-21; the check after the header would allow taking them, at the cost of building the codes).

Tests: the suites of this morning over qualities 3 to 9, tables that grow (fails when the history isn't inserted again), the size bound with exactly that much room. An independent review found no memory error and no illegal stream (170,000 fuzzed encodings, 435,000 corrupted streams against Google's decoder, 18.6 million random prefix codes read alike by the old and
new readers, all under Address Sanitizer), and two slips, fixed: a stream could build its table again at 1 MB for nothing, and a precondition let a 16-entry bucket into the deep finder.

## 2027-01-01, later: an LZ4 encoder, and LZFSE decoding past Compression's (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 10 to 60, other agents and builds beside it: cycles of one core, in turn, the least of each)

**First passes.** Every figure here is of a process that encodes or decodes its files once. A small input repeated is learnt by the branch predictor, and the more a coder branches, the more it gains. The least of 50
passes against the first, samba in chunks of 64 KiB:

| Input | Compression | liblz4 | Bytes |
|---|--:|--:|--:|
| 256 KB | 3.13 → 2.43 | 3.43 → 1.98 | 2.72 → 2.13 |
| 1 MB | 3.56 → 3.22 | 4.13 → 3.31 | 3.30 → 3.00 |
| 4 MB | 4.42 → 4.28 | 4.98 → 4.77 | 3.80 → 3.69 |

Xcode's text files, 24 KB on average, each nine times in a row: Compression 1.72 instead of 2.33. So the figures for those files in the section before this one (LZ4 1.85, LZBITMAP 5.76) are too low; LZBITMAP's first passes
are 8.51 → 7.42 on all of the files, 7.54 → 6.45 on the text, 8.14 → 7.08 on the archive (-13 to -14%). The package's rows of 1 MiB in chunks repeat their input too.

**`LZ4Encoder`**, one fast level: raw blocks, Compression's `bv41` stream (`decmpfs` types 15 and 16), and the `lz4` tool's frame, through `Compressor` as `.lz4(framed:)` and `.lz4Frame`.
Cycles a byte and size, in chunks of 64 KiB (liblz4 1.12's default level, acceleration 1):

| | Bytes | | Compression | | liblz4 | |
|---|--:|--:|--:|--:|--:|--:|
| Xcode's archive (218 MB) | **2.99** | 36.9% | 3.27 | 37.8% | 3.73 | **36.9%** |
| 765 files of Xcode.app (39 MB) | **3.20** | **36.0%** | 3.70 | 38.2% | 4.18 | 36.9% |
| of them text | **2.30** | 20.6% | 2.33 | 21.3% | 2.59 | **20.4%** |
| dickens | **5.90** | **61.3%** | 7.19 | 64.9% | 8.40 | 63.1% |
| samba | **3.23** | **37.0%** | 3.72 | 38.5% | 4.10 | 37.3% |
| mozilla | **3.62** | 51.7% | 3.89 | 52.2% | 4.45 | **51.3%** |
| xml | **2.94** | 24.8% | 3.23 | 26.6% | 3.42 | **24.2%** |
| x-ray | **1.91** | 97.3% | 2.53 | 97.2% | 2.89 | **95.4%** |

As one block of up to 16 MiB: 3.14 against liblz4's 3.48 on the archive (35.2% against 36.1%), 6.06 against 6.74 on dickens (58.1, 62.8%), 3.41 against 4.07 on samba, 3.84 against 4.12 on mozilla,
2.94 against 3.14 on xml (23.0, 22.0%). x-ray is behind there: 2.44 against 1.43 (96.1% against 98.9%: liblz4 skips more of it).

- Four positions at a time are looked up, and the first match chosen by selections: one branch for the four. (A sequence is 10 to 34 bytes of Xcode's segments, and half to three quarters start where the last ended.)
- A table entry is a position's 16 bits and 16 bits of its 5-byte word's hash: whether there's a match is known without loading the candidate, which was on the chain from one match to the next, and 2^13 entries take 32 KB.
  Against entries of 8 bytes with the word itself: -3%, at the same size.
- A match's first 20 bytes are compared without a branch; longer ones 8 bytes at a time.
- Hashing 5 bytes instead of 4: -7% and slightly smaller: a match of 4 saves one byte and costs a misprediction.
- The table is sized by the input, 2 KB up to 4 KB of it: -20% for such files.
- What it writes depends on the input alone; it succeeds with exactly the room its stream takes. An input that changes meanwhile can't take it out of bounds (lengths come from positions, and the table is
  cleared for each input).

Not kept: 16 positions at once in vectors (+28%), 16 or 64 bytes a step for long matches (+1 to +3%), 2^14 entries (+3% for 1% less), inserting a position behind each match (+1%).

**A `decmpfs` chunk.** `Compressor` with `.lz4(framed: true)` into 65,548 bytes (`maximumCompressedSize(forByteCount: 65_536)`; a chunk that doesn't shrink makes a stored block of that size). If the stream is smaller than
the chunk, it is the chunk, `bv41` through `bv4$`; otherwise 0xFF and the chunk's bytes. Ten files written so (types 15 and 16, 1 to 256 chunks, raw ones among them) read back the same through the kernel.

**LZFSE decoding**, whole files that Compression encoded:

| | Before | After | | Compression |
|---|--:|--:|--:|--:|
| xml | 1.20 | **1.04** | -13% | 1.11 |
| dickens | 2.62 | **2.14** | -18% | 2.41 |
| samba | 1.67 | **1.44** | -14% | 1.58 |
| mozilla | 2.24 | **1.93** | -14% | 2.16 |
| x-ray | 3.52 | **3.08** | -12% | 3.61 |

- The bitstream's refill adds bytes under the bits that are left, so the next match's bits don't wait for its load: -1 to -5% alone.
- The next match's three table entries are loaded as soon as their states are known, before its literals and match are copied. Kept as states, LLVM put them on the stack across the copies: -8 to -17% more.
- 14 to 17% more instructions. The same for the literals' loop: +2 to +10%, not kept.
- 60,000 streams, whole, cut, and damaged, between guard pages: the same bytes, sizes, and errors as before.

Checks: 937 tests in debug; 937 in release with the bulk sweeps before LZFSE's change, and the 281 of LZFSE, LZ4, and the formats near them again after it; the portable builds' suites of LZ4, LZFSE (with `Portable`), and `Compressor`; 68 of 68
gates, four of them new; 128 of 128 thresholds, three of them new (no allocations); `Tools/fuzz` for a minute each on two new targets, `lz4-encode` and `lzbitmap-encode`, and on `lzfse` and `lz4-frame`: nothing found. At a load of 45
to 87 `Allocations:Stream_lz4_parallel_8MiB` made 69 to 72 mallocs instead of 62 (tolerance 6); at a load of 20 it makes 62 or 63, before this change and after it.

---

## 2027-01-01: Brotli qualities 3, 4, and 5 against Google's (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 20, other agents building: cycles of one core, least of 0.25 s of runs)

Against Google's brotli 1.2.1 at the same quality, window 22, one call, geometric means over 20 files (Silesia, five web files, two JSONs, random bytes). Before and after are from different runs, each with Google's beside it:

| Quality | Size over Google's: before | after | Cycles over Google's: before | after |
|---|--:|--:|--:|--:|
| 3 | −1.75% | −0.76% | 1.39 | **0.90** |
| 4 | +0.83% | **−1.10%** | 1.09 | 1.01 |
| 5 | +3.67% | **−0.66%** | 1.05 | **0.86** |

Quality 5, bytes and cycles a byte (before, after, Google's):

| File | Before | After | Google | | Before | After | Google | |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| JSON 1.6 KB | 296 | 286 | 290 | −1.4% | 35.3 | 38.9 | 42.5 | 0.92 |
| JSON 119 KB | 13,291 | 12,882 | 13,183 | −2.3% | 23.1 | 19.0 | 22.6 | 0.84 |
| Main.css | 56,523 | 54,275 | 55,454 | −2.1% | 27.5 | 25.6 | 28.1 | 0.91 |
| Main.js | 692,704 | 670,710 | 672,116 | −0.2% | 33.7 | 31.7 | 32.8 | 0.96 |
| dickens | 3,586,549 | 3,390,466 | 3,381,416 | +0.3% | 67.7 | 58.1 | 60.6 | 0.96 |
| xml | 552,974 | 519,353 | 520,795 | −0.3% | 23.5 | 20.2 | 21.6 | 0.93 |
| x-ray | 5,629,844 | 5,422,003 | 5,503,290 | −1.5% | 68.5 | 47.6 | 62.3 | 0.76 |
| samba | 4,627,304 | 4,416,813 | 4,461,158 | −1.0% | 33.5 | 29.1 | 33.7 | 0.86 |
| random | 1,048,590 | 1,048,584 | 1,048,581 | 0.0% | 5.6 | 1.5 | 3.6 | 0.40 |

- **The recorded cause was mostly wrong.** With Google's features switched off one at a time in its source (sizes, mean of 19 files): literal contexts save 0.23% (at most 1.3%), splitting into blocks 0.37% at meta-blocks of 256 KB. What we lacked was its match finder's table, **2^15 buckets of
  16 over a hash of five bytes** where ours had 2^14 over four (1.6%, 4.9% on dickens), and the **static dictionary** (1.0%; 15% on a 2.8 KB page, 2% on the 1.6 KB JSON).
- **`BrotliMatchFinders.swift`** (qualities 3 to 5; one parse, generic over its table): quality 5's buckets with 8 more bits of hash each, all 16 compared at once, and their mask as nibbles, so that one rotation puts the newest first; the last four distances
  tested in one branch; no ring buffer's masks. 139 instructions a byte on dickens for Google's 195 before any of the coding below. Qualities 3 and 4 have Google's "quick" tables, 2 and 4 entries in place of chosen slots: 2^17 of them, quality 4 2^20 of seven-byte strings from 1 MB on.
- **`BrotliMetablock.swift`, `BrotliMetablockWriter.swift`** (4 and 5): Google's greedy splitter for the three categories, over meta-blocks of 512 KB. Literals are always counted by its 13 static contexts, and the histograms of every type and context then clustered by what their codes
  would cost, descriptions included; Google picks 1, 2, or 13 contexts from samples and codes each alone. That is where most files end up smaller than Google's (x-ray −1.5%, osdb −2.0%, which Google codes without contexts).
- **Looking ahead is taken at 115 points, not Google's 175** (quality 5): −0.2% on average for no time.
- **Incompressible data** was most of quality 5's worst row: the tags rule out random candidates, and past 2 KB without a match the parse steps 32 bytes, not 16. The check that stores such blocks samples 64 KB at a time: sampled whole, different alphabets one after the other look like noise (Google's
  quality 4 stores them).
- **Binaries are larger than before at 3 and 4**, as Google's are: mozilla 5.3% and 2.4%, x-ray 1.8% and 6.6%, sao 1.7% and 5.3%, the 119 KB JSON 5.0% and 6.4%; text is smaller (dickens −3.3% and −10.8%). For that, quality 3 takes a third less time; quality 4 half as long on x-ray, but about as long as before on most
  (mozilla 1.03 of Google's cycles before, 1.06 after; dickens 1.12 and 1.15).
- **Qualities 1, 2, and 6 to 9**: the same bytes (42 outputs compared), instructions within 1%. **Quality 5 is now smaller than 6 in less time** (dickens 3,390,466 bytes against 3,547,013): 6 to 9 keep the old table and one code a category. Moving them over is the next step, not taken here.
- **Left**: dickens +0.3%, webster +0.2%, sao +0.4%, Main.html +0.1% at quality 5 (larger meta-blocks give text 0.1% and cost binaries 0.5%); quality 4 is 1.05 to 1.2 times Google's cycles on text and JavaScript; nci is 1% larger at 3 and 4; a 455-byte page 219 bytes for Google's 197. Decoding the 1.6 KB response
  wasn't touched: 1.17 times Apple's cycles in `bench-rivals`, 1.41 in the program these were measured with.

**Tried, not kept**

| | |
|---|---|
| A look-ahead search that starts from the length it needs to win | +8% cycles on dickens, with the dictionary left out of it +2% size on Main.html |
| Meta-blocks of 1 MB | mozilla +0.5%, samba +0.3%, text −0.1% |
| No contexts below 1,000 literals | Main.html +2.1%; below 600 they cost the 1.6 KB JSON 26% of its time |
| Block splitting at quality 3 | samba −1.2%, mozilla −2.2%, but 0.13 of Google's cycles more |
| Prefetching quality 4's next bucket | nothing |
| Literal score 125 or 145, distance bit 27 or 33 | −0.1% here, +0.9% there |

Tests: `BrotliSplitMetablockTests` (every length to 40, every window, dictionary words at each cut, changing statistics, more types than there may be, long last copies, more commands than a meta-block holds, flushed pieces of 1 to 1,000 bytes, sliding windows, lanes, reuse; all three decoders), the corpus and 12,000 mixtures in the bulk set.
An independent review found no memory error and no illegal stream in 167,000 fuzzed cases under Address Sanitizer (8.6 GB), and that quality 4's table, once grown, changed later streams' bytes (fixed).

## 2027-01-01: LZBITMAP encoding 12 to 18% faster, LZMA's selections kept selections (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5 to 50, other agents and builds beside it: cycles of one core, old and new alternated, the least of each)

The two codecs that take most of the extraction of Xcode's `.aea`, on its own data: LZMA on 78 of the 623 compressed segments of 16 MiB (every eighth), LZBITMAP on 13 of them decoded and
cut into 64 KiB (218 MB), and on 765 files of Xcode.app (39 MB), each 64 KiB with 64 KiB of room as `decmpfs` has it. Cycles a byte; `lzma-turbo` is 7-Zip's assembly loop in xaea's fork (64c2208).

| LZMA decoding, by how small the segment got | Segments | Before | After | lzma-turbo |
|---|--:|--:|--:|--:|
| under 15% | 29 | 7.80 | **7.70** | 8.21 |
| 15 to 25% | 32 | 18.84 | **18.63** | 19.86 |
| 25 to 50% | 12 | 23.63 | **23.44** | 24.89 |
| over 50% | 2 | **43.45** | 43.57 | 45.59 |
| stored, for the most part | 3 | **6.60** | 6.62 | 6.94 |
| all | 78 | 15.63 | **15.49** (-0.9%; instructions -3.0%) | 16.47 |

| LZBITMAP encoding, 64 KiB chunks | Before | After | | Compression |
|---|--:|--:|--:|--:|
| Xcode's archive | 7.91 | **6.96** | -12.0% | 8.88 |
| Xcode's files | 8.17 | **6.96** | -14.7% | 9.28 |
| of them text (average 24 KB) | 7.01 | **5.76** | -17.8% | 8.30 |
| of them Mach-O | 8.31 | **6.79** | -18.3% | 9.20 |
| random | 8.78 | **8.29** | -5.6% | 10.5 |

**LZBITMAP's encoder**, the same bytes as before (Compression's):

- Whether a group repeats the one a period back is compared in general registers, by loads of its own (-3.3%). It was taken from the vectors, some ten cycles later, and one group in six is mispredicted there.
- A byte repeated through a group is inserted once (-2.9%): its eight positions share a bucket, and each insertion waited for the store of the one before.
- In an input of 64 KiB or less the table's entries are positions, so the candidates are addressed from them directly, not through a vector and back (-4.8%). A copy of the loop for it; longer inputs keep the other.
- One loop over a chunk's groups where the room can't run out, instead of blocks of 16 whose end was mispredicted (-1.8%).
- After an input of 8 KB or less only the buckets it filled are emptied, not all 512 KB (12,000 cycles): 11% on Xcode's text files. **Such an input is encoded from a copy**, since the
  buckets are found by hashing it again: a review showed that an input changing meanwhile (a mapped archive) left positions behind that the next call believed, and read out of bounds.
  With the copy, its probe finds none in 3 × 2,000 calls.

**LZMA**: LLVM guesses whether a selection is predictable, and turns it into a branch where it thinks so. Any change around the loop could tip it: with the loop's mode as a type, the same
source went from 15.7 to 19.1 cycles a byte. Bytes' new `unpredictableSelect` (`__builtin_unpredictable`, which marks the `select`; no assembly) keeps every bit's selections, and the mode
is a type now, so it can't become a run-time value as the loop grows.

**LZBITMAP decoding**: 16 groups of nothing but literals are copied as 128 bytes: the first megabyte of mozilla in 64 KiB chunks 0.737 → 0.620 cycles a byte (Compression 0.520: from 1.42 to
1.19 times). Others -3 to +1.5% (dickens 0.584 → 0.587, xml 0.677 → 0.687, samba 0.723 → 0.701, Xcode's 0.762 → 0.766). Xcode's own data was ahead already: LZBITMAP 0.92 of Compression's cycles, LZFSE 0.98, LZ4 0.88.

**LZ4 for `decmpfs`** (types 15 and 16; `COMPRESSION_LZ4`, the `bv41` framing): there is no LZ4 encoder here, only decoders. Compression's, on the same chunks:

| | LZ4: cycles a byte | size | LZBITMAP (ours): cycles | size |
|---|--:|--:|--:|--:|
| Xcode's archive | 3.25 | 37.8% | 6.96 | 29.8% |
| Xcode's files | 3.39 | 38.2% | 6.96 | 28.9% |
| of them text | 1.85 | 21.3% | 5.76 | 19.7% |

Its streams decode with our framed decoder. For text it costs a third of the cycles for 8% more space, which is why xaea chooses it for small and text files.

Chunks that don't compress: 6 of 3,328 in the archive (0.2%). Giving up on them early without changing any output can't save anything: a chunk is stored when it reaches its own size, which
random data does only at its end.

No gain, not kept (LZMA unless said, cycles a byte against the version it changed):

- Normalizing without a branch: everywhere +5 to +6%, in matched literals only (the fork's change) +2.5%. It lengthens every bit's chain by a cycle or two; the branches it saves cost less than that.
- A step of 5 cycles instead of 6 (both outcomes' ranges from `mul` and `msub`, both shifted before the selection): right on its own, nothing in the loop (+1 to +2%), since finding a
  bit's probability is a second chain of 6. With four grandchildren in one load, that one is 4.7, and the next input byte read ahead: -0.1 to -0.8% for 11% more instructions.
- Direct bits by division (two mispredictions fewer a match, 15% of all of them): +1.6%. They were decided early, off the chain, and cost next to nothing. Trees written out: +0.2%.
- LZBITMAP encoding: a block's buckets prefetched +4.9%; the slow choice taken only where it can differ +3.7%.
- LZBITMAP decoding: blocks of literals found in the vector pass: mozilla -12%, the others +1 to +7%.

Checks: 928 tests in release with the bulk sweeps, and in debug; the portable builds' LZBITMAP and LZMA suites; 64 of 64 gates; 125 of 125 thresholds; `Tools/fuzz` for a minute each on lzma, lzma2, xz, lzip, lzbitmap: nothing found.

---

## 2027-01-01: the DEFLATE encoder past libdeflate 1.27 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 42, other agents building: cycles of one core)

Yesterday's encoder took 1.01 to 1.4 times libdeflate's cycles on nearly every row. It's ahead now at all nine levels but for three rows: JSON (119 KB) at level 1 (1.07), Main.css at level 7 (1.10), and xml at level 1 (level). Every byte of output is the same as before. Cycles a byte, the least of 2
rounds in turn (old, new, libdeflate):

| File | Level 1 | Level 2 | Level 4 | Level 6 | Level 9 |
|---|---|---|---|---|---|
| dickens | 14.3, **12.8**, 13.7 | 23.7, **18.4**, 20.0 | 29.0, **23.5**, 25.7 | 40.5, **36.3**, 37.0 | 77.2, **69.7**, 73.0 |
| xml | 6.73, 6.38, 6.34 | 10.7, **8.29**, 8.86 | 12.3, **9.82**, 10.6 | 16.1, **14.2**, 14.8 | 34.8, **32.6**, 35.2 |
| samba | 9.75, **7.99**, 9.04 | 15.0, **11.8**, 12.7 | 17.3, **14.0**, 15.0 | 23.9, **21.3**, 22.2 | 49.3, **46.7**, 51.8 |
| Main.js | 8.84, **8.19**, 8.24 | 13.5, **10.4**, 11.3 | 16.6, **13.4**, 14.3 | 22.0, **19.9**, 20.8 | 44.7, **42.3**, 45.6 |
| Main.css | 6.91, **5.47**, 5.78 | 10.5, **7.44**, 8.61 | 12.8, **10.2**, 10.7 | 19.7, **16.7**, 17.0 | 33.3, **31.2**, 33.4 |
| x-ray | 23.4, **13.2**, 22.1 | 32.4, **25.5**, 27.9 | 32.6, **25.5**, 27.9 | 37.2, **28.4**, 31.3 | 41.4, **32.8**, 35.8 |
| JSON, 119 KB | 4.20, 4.06, **3.81** | 7.15, **4.57**, 5.79 | 9.08, **5.87**, 7.48 | 14.9, **11.9**, 16.5 | 93.4, **91.7**, 102 |
| random, 1 MB | 20.5, **6.14**, 20.2 | 30.6, **23.6**, 26.7 | 30.7, **23.5**, 27.0 | 32.6, **24.5**, 28.5 | 33.4, **24.9**, 28.2 |
| 200 × 1 KB | 32.9, **21.0**, 28.8 | 50.8, **27.8**, 44.2 | 49.8, **27.6**, 44.7 | 53.3, **30.3**, 47.2 | 56.0, **33.4**, 49.4 |
| a flat screenshot | 2.78, **2.47**, 2.75 | 4.69, **3.06**, 3.44 | 5.29, **3.65**, 4.05 | 6.24, **5.32**, 6.79 | 26.3, **25.6**, 27.8 |
| a photo's filtered rows | 22.9, **7.13**, 22.1 | 34.1, **27.1**, 30.0 | 34.0, **27.1**, 30.1 | 37.4, **29.2**, 32.6 | 37.7, **29.5**, 32.4 |

At levels 1 and 6 also: 1,000 × 64 B 369 → **150** (280) and 440 → **159** (379); 50 × 4 KB 18.4 → **15.2** (16.5) and 36.0 → **26.8** (32.0); JSON of 1.6 KB 16.3 → **10.2** (14.9) and 25.0 → **14.1** (24.5).

- **One address for all tables** (`MatchTables`), and a parser's state in a local that's never lent out: each position had loaded three tables' addresses and masks from memory. With the next two: 85 instructions a byte → 52 at level 2 (dickens), and −17 to −34% of the cycles there, −7 to −25% at level 6 on files of 100 KB and more.
- **Two copies of each parser**: far from the data's end nothing checks a length.
- **Blocks are split by sums of the symbol counts**, made every 512 symbols, where every symbol had counted in two places.
- **Insertions after a match without asking how many** (levels 1 to 4): eight at a time, then seven of which those past the match go to a place that's nobody's. −8% at level 1 on dickens, −13% on JSON at level 2. The lazy levels got only the eights: with the seven, Main.css lost 4%.
- **Level 1 compares both entries of a bucket before it asks whether they're in the window** (from 32 KB on, where whatever they say is in the input): that question can't be predicted where there are few matches. x-ray 21.9 → 12.8, photos 21.8 → 7.5, random data 19.9 → 6.2, in the same run.
- **Three or seven** (added after the merge): with seven steps always, PNGs of photos at level 1 took 10% more instructions than before and broke BytesImage's limits. Where a block's matches were 5 bytes or fewer on average (photos 4.0 to 4.9, text 5.2 and up) the next one's shortest matches take three steps: 347 → 314 M instructions for a
  photo at the same cycles. In text that question can't be predicted (dickens +7% cycles), so there it's seven. An image encoder says what its data are (`isPixels`) and always gets three or seven. PNGs against the code before: level 1 −3 to −35% cycles, small ones at levels 6 and 9 −32% instructions.
- **The block writer** masks a run's last three literals instead of asking how many there are, and has one table entry for a symbol's code, base, and extra bits. −2% on large files, −5 to −14% on streams up to 4 KB, which also lose the table of 256 match lengths made for each block.
- **Streams up to 8 KB don't empty the tables** (128 or 192 KB of stores): they begin where the last one ended, and what's before that isn't theirs. Once for 64 KB of streams instead of once for each.

**Tried and rejected.** A bucket as one 32-bit load and store: 2.7 times as long in runs of one byte, each position waiting for the store before. Comparing 8 bytes of both entries at once, with no branch but one: −39 to −64% where there are few matches, but +8% on Main.js, since whether it's a match is known later. Measuring both matches and choosing without a branch: LLVM
made branches of it in three forms, and the plain order was 2 to 8% faster once the insertions had changed. For the **decoder**, 48 bytes of each match at once, as libdeflate copies: xml −5%, Main.js −2%, but Main.css +3.6% and 1 KB streams +2.4%; 32 bytes a round after the first 32: xml −3 to −4%, samba −1.7%, Main.js −1.4%, but JSON up to +2.7%, 1 KB +1%, a flat image +1.5%. Neither was kept: decoding is as it was, 1.01 to 1.09 of libdeflate's.

**Two defects that a review found**, and no test, nor 1,600 random streams against the old encoder: after history with no block behind it (the parallel encoder's empty last chunk, `DeflatePieceEncoder`'s empty piece) the next short stream took the history's positions for its own, read past its input, and wrote a stream that doesn't inflate; and after 98,304 bytes of
flushes of fewer than 5 bytes the window lagged behind (valid, 2 or 3 bytes larger than before). Both have tests that failed first, and the random streams have pieces behind history now: 6,000, all the same as the old encoder's.

## 2026-12-31, night: every codec against its rivals, on the final code (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3 to 4)

`Tools/bench-rivals BytesCompression CompressionBenchmarks`: 666 rows in processes of their own, three rounds in turn, medians. One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. One core. Each of the 287 things compared by the cycles of our best form (whole input, in pieces, as a message) against the best of libdeflate, zlib, zlib-ng, libzstd, Google's brotli, liblz4,
liblzma, libbz2, and Apple's Compression. For encoders **speed alone is compared here, not size**; sizes level by level are in the sections below and in `../Writeups/Comparisons-Plan-2026-12-30.md` (I9).

| | Rows | Ahead | Level | Behind | Our cycles, best other = 1 |
|---|--:|--:|--:|--:|---|
| Adler-32 | 2 | 2 | 0 | 0 | 0.51 to 0.72 |
| CRC-32, CRC-64 | 5 | 3 | 2 | 0 | 0.03 to 1.00 |
| XXH64 | 2 | 1 | 0 | 1 | 0.97 to 1.03 |
| Inflate | 21 | 7 | 1 | 13 | 0.50 to 1.10 |
| Inflate zlib | 1 | 0 | 0 | 1 | 1.07 |
| Deflate 1 | 12 | 0 | 0 | 12 | 1.04 to 1.17 |
| Deflate 6 | 13 | 2 | 0 | 11 | 0.39 to 1.24 |
| Deflate 9 | 2 | 0 | 0 | 2 | 1.00 to 1.06 |
| Brotli decode q5 | 8 | 6 | 0 | 2 | 0.68 to 1.17 |
| Brotli decode q11 | 7 | 6 | 0 | 1 | 0.66 to 1.17 |
| Brotli encode q1 | 8 | 8 | 0 | 0 | 0.59 to 0.88 |
| Brotli encode q5 | 9 | 2 | 1 | 6 | 0.82 to 1.59 |
| Brotli encode q9 | 2 | 2 | 0 | 0 | 0.64 to 0.68 |
| Zstd decode | 37 | 37 | 0 | 0 | 0.79 to 0.94 |
| Zstd encode L1 | 27 | 16 | 4 | 7 | 0.93 to 1.05 |
| Zstd encode L3 | 34 | 20 | 10 | 4 | 0.68 to 1.07 |
| Zstd encode L2 | 2 | 2 | 0 | 0 | 0.96 to 0.97 |
| Zstd encode L4 | 2 | 2 | 0 | 0 | 0.98 to 0.98 |
| LZMA decode | 5 | 5 | 0 | 0 | 0.70 to 0.77 |
| LZRAVEN decode | 9 | 5 | 2 | 2 | 0.89 to 1.08 |
| LZ4 decode | 12 | 10 | 2 | 0 | 0.92 to 1.00 |
| LZFSE decode | 6 | 2 | 0 | 4 | 0.66 to 1.11 |
| LZVN decode | 6 | 5 | 1 | 0 | 0.79 to 1.03 |
| LZFSE encode | 12 | 12 | 0 | 0 | 0.30 to 0.79 |
| LZVN encode | 12 | 11 | 0 | 1 | 0.30 to 1.05 |
| LZBITMAP decode | 10 | 2 | 3 | 5 | 0.88 to 1.37 |
| LZBITMAP encode | 14 | 14 | 0 | 0 | 0.78 to 0.92 |
| BZip2 decode | 7 | 7 | 0 | 0 | 0.17 to 0.43 |
| **all** | **287** | **189** | **26** | **72** | |

**Behind by more than 5%** (42; 30 more are behind by less, which three rounds can't tell from a tie):

| Behind | Cycles | Time | Against |
|---|--:|--:|---|
| Brotli encode q5 random (1.0 MB) | 1.59 | 1.62 | Google |
| LZBITMAP decode mozilla (64 KB × 16) | 1.37 | 1.34 | Compression |
| Deflate 6 JSON (1.6 KB) | 1.24 | 1.23 | zlib |
| Deflate 6 x-ray (8.1 MB) | 1.20 | 1.20 | libdeflate |
| Brotli encode q5 x-ray (8.1 MB) | 1.19 | 1.21 | Google |
| Brotli decode q5 JSON (1.6 KB) | 1.17 | 1.12 | Apple Compression |
| Brotli decode q11 JSON (1.6 KB) | 1.17 | 1.13 | Apple Compression |
| Deflate 1 Main.css (375.7 KB) | 1.17 | 1.16 | libdeflate |
| Deflate 1 JSON (119.0 KB) | 1.16 | 1.16 (level) | libdeflate |
| Deflate 6 random (1.0 MB) | 1.16 | 1.10 (level) | libdeflate |
| Deflate 1 small streams 50 × 4 KB dickens | 1.15 | 1.16 | libdeflate |
| Deflate 1 JSON (1.6 KB) | 1.15 | 1.12 | zlib |
| Deflate 1 small streams 200 × 1 KB dickens | 1.15 | 1.14 | libdeflate |
| Deflate 6 Main.css (375.7 KB) | 1.15 | 1.15 | libdeflate |
| Deflate 6 small streams 50 × 4 KB dickens | 1.14 | 1.13 | libdeflate |
| Deflate 6 small streams 200 × 1 KB dickens | 1.12 | 1.12 | libdeflate |
| Deflate 6 small streams 1000 × 64 B dickens | 1.12 | 1.08 (level) | libdeflate |
| Deflate 6 xml (5.1 MB) | 1.11 | 1.11 | libdeflate |
| Deflate 1 small streams 1000 × 64 B dickens | 1.11 | 1.14 | libdeflate |
| Brotli encode q5 dickens (9.7 MB) | 1.11 | 1.12 | Google |
| LZFSE decode xml (5.1 MB) | 1.11 | 1.11 | Compression |
| Inflate flushed every 256 B (`Bytes, as a message`) | 1.10 | 1.01 (level) | libdeflate |
| Deflate 6 dickens (9.7 MB) | 1.10 | 1.10 | libdeflate |
| Deflate 6 samba (20.6 MB) | 1.10 | 1.09 | libdeflate |
| LZFSE decode dickens (9.7 MB) | 1.09 | 1.07 | Compression |
| Inflate xml (5.1 MB) | 1.09 | 1.06 | libdeflate |
| Inflate flushed every 16 KB | 1.09 | 1.10 (level) | libdeflate |
| Inflate gzip xml (5.1 MB) | 1.08 | 1.02 (level) | libdeflate |
| Deflate 6 Main.js (3.8 MB) | 1.08 | 1.08 (level) | libdeflate |
| LZRAVEN decode JSON (1.6 KB) | 1.08 | 1.06 | Compression |
| Inflate Main.js (3.8 MB) | 1.08 | 1.08 (level) | libdeflate |
| Deflate 1 Main.js (3.8 MB) | 1.08 | 1.07 (level) | libdeflate |
| Brotli encode q5 xml (5.1 MB) | 1.08 | 1.09 | Google |
| Inflate gzip Main.js (3.8 MB) | 1.07 | 1.07 (level) | libdeflate |
| Inflate zlib Main.js (3.8 MB) | 1.07 | 1.06 | libdeflate |
| Deflate 1 xml (5.1 MB) | 1.07 | 1.02 (level) | libdeflate |
| Deflate 1 samba (20.6 MB) | 1.07 | 1.02 (level) | libdeflate |
| Zstd encode L3 Main.css (375.7 KB) | 1.07 | 1.06 | libzstd |
| Deflate 1 x-ray (8.1 MB) | 1.06 | 1.06 | libdeflate |
| Deflate 9 dickens (9.7 MB) | 1.06 | 1.06 | libdeflate |
| LZFSE decode samba (20.6 MB) | 1.06 | 1.04 (level) | Compression |
| Brotli encode q5 samba (20.6 MB) | 1.06 | 1.05 | Google |

- **DEFLATE against libdeflate is what's left**: decoding 1.01 to 1.10 (ahead on other files, on small ones, and on gzip's members), encoding 1.04 to 1.17 at level 1, 1.08 to 1.24 at level 6, 1.06 at most at level 9.
- **Brotli**: level 1 is ahead on every file (0.59 to 0.88). The rows `Bytes, engine`, 1.15 to 1.76 times Google's on seven of the eight, are the encoder for streams of unknown length, not what one call uses. Level 5 is behind on most, by 59% on random data.
- **Zstandard decoding, LZMA, bzip2, LZ4, and every encoder of Apple's formats but one row of LZVN** are ahead or level throughout.

## 2026-12-31, evening: `.xz` files in blocks of 192 MiB (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 to 10)

A block over 128 MiB decoded in order, and `xz -9` makes blocks of 192: everything packed by `xz -9 -T0` took one core. The limit for `.xz` blocks and lzip members is 192 MiB now (`ParallelStreamSource.maximumIndexedUnitSize`); the memory allowed says how many decode at once, as before. And when every block has a slot of its own, there are
no two slots more beside them, which kept two decoders from starting. `unwrap extract`, medians of 3 to 5 in turn:

| | before | now | `xz -dcT0` | 7-Zip |
|---|--:|--:|--:|--:|
| 2 GB, `xz -9`, 10 blocks | 8.8 s, 130 MiB | **2.28 s**, 1,829 | 2.50 s, 2,848 | **1.63 s**, 2,228 |
| 1.7 GB, `xz -9`, 9 blocks | not measured | 1.72 s, 1,813 (1.97 with the slots) | 2.33 s, 2,443 | **1.59 s**, 1,883 |
| 2 GB, `xz -6`, 80 blocks | 0.62 s, 1,075 (7-Zip then 0.66) | **0.68 s**, 1,074 | 1.55 s, 2,035 (then) | 0.74 s, 950 |

7-Zip stays ahead with `xz -9`: ten blocks of 192 MiB are more than the 2 GiB allowed (64 MiB a core), so 8 decode, then 2. `.zst` in frames and `.lz4` didn't have the problem (0.45 s for `pzstd`'s 0.43; 0.33 for `lz4`'s 0.61).

## 2026-12-31, later: the DEFLATE encoder chooses its chains by the data (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; cycles of one core, thresholds running beside it)

The section below was measured on text and one X-ray. The PNG encoder's thresholds found what it did to images: +16% and +19% instructions at levels 6 and 9, and in cycles up to **53%** slower where an image is flat (`3dcursedlabyrinth-mazegame.png`,
level 6: 8.0 cycles a byte as committed, 12.3 with four hops, 6.4 now). Putting a position before the others loads what the position before it just stored, a chain through every byte of a long match; following is only cheaper where searches are long.

Now every stream starts with single hops, counts how many positions its searches go on to, and decides after 16 KB and at each block's end: four hops from 1.5 positions a byte on, one again under 1. The output is the same (2,916 outputs, byte for byte). Cycles against the committed encoder, geometric means and extremes:

| | Files | Yesterday's (always four) | Now |
|---|--:|--:|--:|
| Text and other files, level 6 | 11 | −6.8% (−14.2 to +3.3) | −7.1% (−15.6 to −0.1) |
| Text and other files, level 9 | 11 | −15.3% (−22.6 to +7.9) | −15.2% (−22.3 to +1.1) |
| Flat images (screenshots, icons, a map), level 6 | 4 | +18 to +53% | −20 to −4% |
| Photos and textures, level 9 | 4 | −21 to −10% | −19 to −9% |
| `Encode:level_6,4_bytes`, instructions | 1 | +15.8% | **−5.5%** |
| `Encode:level_9,4_bytes`, instructions | 1 | +19.4% | **−4.2%** |

- **Two losses found on the way**, both in yesterday's version too: `longestMatch` had become a call in the lazy parser (`@inline(__always)` was declined once it had grown; `@inline(always)`), and then every match copied the 259-byte table of length slots (a `Span` now). A gate forbids both (`codegen-gates.tsv`).
- **Counting beat sampling.** Searches at 64 sampled positions, weighted, couldn't tell the gate's image from XML: a few searches of 600 steps make the mean. The parser's own count costs a few instructions a search, less than what the two fixes above gave back.
- **Prefetching the next buckets** stays for the greedy levels and for four hops; with single hops it costs 4 instructions a byte for nothing.
- Memory: the 256 KB of links are allocated when a stream first needs them. `osdb` at level 9 stays with single hops, where four would give 7%.

## 2026-12-31: the DEFLATE encoder against libdeflate 1.27 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5 to 25, other agents building: cycles of one core)

libdeflate 1.27 got up to 62% faster at level 9 by keeping four positions in each entry of its hash chains, which is why our level 9, once level with it, was 1.26 to 1.30 times its cycles. Cycles a byte, whole files, least of many runs; sizes in % of the
input are the same before and after, and every byte of 2,916 outputs too (nine levels, whole and in pieces, one encoder used again, twelve Silesia files and the web's):

| File | Level | Before | After | libdeflate 1.27 | Size: Bytes, libdeflate |
|---|--:|--:|--:|--:|---|
| dickens | 2 | 24.2 | 23.2 | 19.9 | 39.73, 39.77 |
| | 4 | 29.7 | 28.4 | 25.6 | 38.94, 38.98 |
| | 6 | 47.8 | **41.2** | 36.9 | 37.85, 37.87 |
| | 9 | 94.0 | **76.8** | 72.7 | 37.38, 37.38 |
| samba | 2 | 15.3 | 14.7 | 12.6 | 26.37, 26.36 |
| | 4 | 17.6 | 16.9 | 14.9 | 25.76, 25.70 |
| | 6 | 25.4 | 23.9 | 21.6 | 24.68, 24.70 |
| | 9 | 66.3 | **50.7** | 51.2 | 24.38, 24.39 |
| x-ray | 2 | 33.7 | 31.9 | 27.7 | 71.49, 71.49 |
| | 6 | 37.0 | 38.2 | 30.9 | 70.78, 70.78 |
| | 9 | 40.8 | 44.1 | 35.7 | 70.65, 70.65 |

- **Four hops a link** (`Hops`; the lazy levels, 5 to 9): following a chain is a load that waits for the one before, from tables larger than the first cache; now every fourth step waits, for a load begun four steps earlier. Putting a position before
  the others takes one more load, so data that hardly has matches pays (x-ray: +3% at 6, +8% at 9), and an encoder at these levels has 192 KB more. The greedy levels search a few entries, and keep single hops.
- **The next hashes' buckets are prefetched** (`MaskedTable.prefetch`): −3 to −6%. The tables are 256 KB, the first cache 128 KB; 26% of the cycles waited, libdeflate's 3%.
- **The depth is tested before the next position is loaded**, not in one compare with it: −2% at level 6.
- **Position and hashes in locals** instead of an `inout` struct (which its tables keep in memory): greedy −3 to −7% with the counters too; the lazy parser runs out of registers with those (+1 to +3%), so they stay in memory there.
- **Left**: 1.10 to 1.24 times libdeflate's cycles at levels 2 to 6, the same on every file: mispredicted branches cost us more, and the lazy parser spills (three tables' addresses where libdeflate has one).

**Encoders by size, not by level number.** At the same level the sizes are libdeflate's within 0.3% (DEFLATE), libzstd's and Google's to the byte (Zstandard 1 to 4, Brotli 1), so those rows compare the same work: Zstandard a tie, Brotli 1 0.59 to 0.89 of Google's
cycles. Brotli 5 is 2 to 6% larger than Google's in 0.97 to 1.20 times its cycles, a loss on both counts: Google's models literals by context and splits blocks, ours doesn't.

## 2026-12-31: linked `.lz4` files on three tasks, raw LZ4 and Brotli decoding past their rivals (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5 to 20, other agents building: cycles and instructions are the firm numbers)

**A `.lz4` file of linked blocks** (`lz4`'s default from 1.12; 212 MB, 256 KB blocks, content checksum), whole programs, best of 11, each round's old output removed in the time (about 10 ms):

| | Before | After | lz4 1.12 |
|---|--:|--:|--:|
| `unwrap extract` | 0.099 s | 0.064 s | 0.062 s |
| `unwrap test` (10 ms of it the launch) | 0.084 s | 0.051 s | 0.050 s |
| CPU, extracting | 0.10 s | 0.08 s | 0.08 s |

- **Why:** one task read, decoded, hashed (XXH32, half as long as decoding), and copied each byte into the pool; lz4 does each on a thread. `HashedLZ4Source` has a task that reads, one that decodes straight into
  the pool's buffers (each after a copy of the 64 KiB before it: no copy of everything), and one that hashes before it hands a block on. Decoding and hashing overlapped, `test` took 0.062 s for 0.082; reading too, and the
  faster LZ4 loop below, the rest.
- `.br` and `.zst` files don't come this way (the `.br` of the same file takes 0.281 s for 0.331, from the decoder below): Brotli has no checksum, and Zstandard's XXH64 is about 8% of its decoding (`Tools/profile`): a task for it would save that at most.
- **Found on the way:** a legacy frame (`lz4 -l`) after one that states its content size was refused (`.mismatch`): the size was still the frame's before it.

**Raw LZ4**, cycles of one core (thousands; a program that decodes in a loop, best of 9), before and after, and over liblz4 (before, in that program; after, over the faster of it and Compression, `Tools/bench-rivals`,
medians of 3 rounds):

| File | Before | After | | Instructions | Over the rival: before | after |
|---|--:|--:|--:|--:|--:|--:|
| x-ray | 4,556 | 3,434 | −25% | −1.6% | 1.30 | 1.01 (tie) |
| mozilla | 46,808 | 37,850 | −19% | +7.3% | 1.17 | 0.94 |
| samba | 18,498 | 15,290 | −17% | +4.6% | 1.16 | 0.95 |
| xml | 4,699 | 3,645 | −22% | +1.6% | 1.23 | 0.94 |
| dickens | 12,106 | 11,541 | −5% | +13% | 1.04 | 0.99 |
| JSON 1.6 KB | 0.83 | 0.74 | −10% | +4.0% | 0.98 | 0.96 (tie) |

- **Why:** mispredictions. On mozilla 36% of our cycles were discarded, 21% of liblz4's, with fewer instructions than it (`Tools/counters`). The shortcut took only sequences short in both lengths; any other went through
  the checked path, a branch for each check and each copy's end.
- **What each step gave** (cycles, thousands: x-ray, mozilla, dickens): one fast loop for every length, 4,051, 44,477, 12,767; a short match as 8 + 8 + 2 bytes whatever its length, from offset 8 on, 3,932, 42,099, 12,770; the
  literals' count added last to the next token's address, 3,997, 39,540, 11,566; long copies 64 bytes a step (32 before), 3,434, 37,850, 11,541.
- **More instructions, on purpose**: the moves are unconditional. No row of LZ4's has an instruction threshold.
- `Stream source lz4 linked`, new rows: 32 MiB in 3.66 ms, 7.52 on one task, for 9% fewer cycles; 35 and 37 mallocs at 8 and 32 MiB (thresholds).

**Brotli decoding**, cycles before and after (`Tools/bench-rivals`, medians of 3 rounds, the two builds one after the other), and over Apple's in the same run:

| File | q5: before | after | | over Apple's | q11: before | after | | over Apple's |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| dickens | 62.9 M | 46.5 M | −26% | 1.11 → 0.83 | 54.1 M | 40.9 M | −24% | 1.05 → 0.78 |
| x-ray | 112.3 M | 91.3 M | −19% | 1.25 → 1.01 | 133.1 M | 124.0 M | −7% | 0.99 → 0.93 |
| samba | 92.9 M | 77.5 M | −17% | 0.98 → 0.81 | | | | |
| xml | 12.5 M | 10.4 M | −17% | 0.96 → 0.79 | 12.0 M | 10.1 M | −16% | 0.96 → 0.80 |
| Main.js | 13.3 M | 9.8 M | −26% | 0.94 → 0.69 | 13.7 M | 10.4 M | −24% | 0.91 → 0.68 |
| Main.css | 1,039 K | 679 K | −35% | 1.09 → 0.73 | 1,072 K | 765 K | −29% | 1.06 → 0.77 |
| JSON 119 KB | 284 K | 193 K | −32% | 1.27 → 0.86 | 318 K | 269 K | −16% | 1.12 → 0.94 |
| JSON 1.6 KB | 11.8 K | 10.7 K | −9% | 1.31 → 1.17 | 15.0 K | 14.3 K | −5% | 1.23 → 1.17 |

(x-ray at q11 from three runs of each build in turns, the least of each: its medians moved 8% in a run. Streaming in 64 KB and 4 KB pieces gains as much, but for the 1.6 KB response's 2 to 5%.)

- **Why:** waiting, not work: on JSON 2% of the cycles were discarded and 51% stalled (with the smaller steps below in, Apple's 38%). Each command waited for its symbol's entry, then for the command table's, to know how many extra bits to pass, and then for the copy's length, to
  know the distance's tree (two more loads). x-ray's literal runs ended in two loops, each end mispredicted.
- **Entries that say how far to go** (`BrotliPrefixCodes.Followers`): a command's and a distance's entry has its code's and extra bits' length together, and a command's its distance context. The next symbol waits for one load. Most of
  the gain: dickens q5 61.6 → 45.9 M, JSON 264 → 191 K.
- **A context's tree in one load** (`addContextTrees()`), literal runs in one loop with a way out after each, the shift by the entry as it is, and the copy without checks made above: −1 to −10% together. Instructions of it all −3 to −19%.
- **Left:** the 1.6 KB response is half reading codes and building their tables (`readComplexCodeLengths`, `HuffmanTable.build`). x-ray's codes past 8 bits are a branch each, as Apple's are.

## 2026-12-30: how many tasks one stream is worth on 32 cores (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

Whole programs (`unwrap test`), a build whose settings come from the environment. Every default stays:

| Setting | Tried | Seconds |
|---|---|---|
| Tasks for one DEFLATE stream (212 MB, `.gz`) | 4, **5**, 6, 7, 10 | 0.078, **0.071**, 0.070, 0.070, 0.070 |
| The same in a ZIP | 4, **5**, 6, 7 | 0.082, **0.073**, 0.071, 0.070 |
| bzip2 decoders | 8, 16, 24, 28, **32** | 0.114, 0.070, 0.058, 0.056, **0.055** |
| `DecodingShares`' threshold | 1.5 to 6 (**2.5**) | 0.037 with each |

A DEFLATE stream is as fast as the one task that joins its parts: past 5 there's 1 to 4%, for a core each.

## 2026-12-29: PPMd variant I, ZIP's method 98 (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 10 to 60, other agents building: instructions are the firm numbers)

`PPMdZipDecoder` against 7-Zip 26.00 (`7zz t -mmt1`), whole programs on one core, order 6 and 16 MB, billions of instructions and of cycles, **one run each** (ours three rounds in one process, divided by three;
not repeated on a quiet machine). x5 restarts a full model, x9 cuts it off.

| Input | Ours | 7zz | Instructions | Cycles |
|---|--:|--:|--:|--:|
| dickens, x5 | 1.87, 1.88 | 2.24, 1.75 | −17% | **+7%** |
| dickens, x9 | 1.94, 1.94 | 2.25, 2.06 | −14% | −6% |
| samba, x5 | 5.61, 2.94 | 8.48, 3.50 | −34% | −16% |
| samba, x9 | 6.22, 4.44 | 8.83, 5.37 | −30% | −17% |
| variant H (7z), dickens | 2.31, 2.61 | 2.14, 2.75 | +8% | −5% |
| variant H (7z), samba | 6.66, 3.55 | 8.33, 3.77 | −20% | −6% |

`Counts:Pieces_512_PPMdZip` and `Counts:Pieces_65536_PPMdZip` (new): 656.3 and 655.9 M instructions for the first megabyte of `speed-o6-x5.zip`, 0 mallocs. In eight processes seven were within 0.1% and one 0.4% over; the check
against their thresholds failed once on a busy machine (0.56%, limit 0.5%), with the same code.

Variant H after its accessors, masked search, and stream driver became shared with I: 7z's rows 2.261 G (2.259 on 2026-12-27; a row moves 0.1–0.2% by itself), RAR 2.9's 202.7 M (202.6). Its thresholds and codegen gates hold as they were.

**`ChunkedDecompressor` never said that its input had ended.** No format it was used with needed to know; PPMd's last symbols wait for `.finish`, so every ZIP entry that was encrypted, cut by a split set, or larger than one
chunk (1 MiB) ended in `insufficientData`. It passes `.finish` now, to the formats that wait for it (`DecompressionFormat.waitsForFinish`); the others' calls are what they were.

Checked against what 7-Zip extracts (`nativezip-ppmd`): orders 2 to 16, 1, 4, 32, and 256 MB, x5 and x9; every cut of a prefix, a byte at a time, cut short, short streams after long ones; 5,000 random and damaged streams of 64 K symbols in blocks
of 4 KiB to 1 MiB (in release; a smaller set in debug, with the model's checks of its memory on). The 256 MB models probably never fill (x5 and x9 give the same size), so filling one that large isn't covered.

## 2026-12-29: large DEFLATE and bzip2 streams on several cores, in every format (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5 to 20)

One stream without marks (gzip, zlib, or raw DEFLATE), or bzip2's blocks, decoded by several tasks for archives: `ParallelInflateSource` over `InflateWork`, `ParallelInflater`'s engine, chosen by `ParallelStreamSource.make` and, for a member of a
container, `makeShare`. How many tasks: BytesAsync's `DecodingShares`, by what the other members leave idle. Whole programs (`Tools/compare-runs`, the least of 7 runs), the 212 MB of the Silesia corpus as one file:

| `unwrap test` | One core | Now | CPU | Peak memory |
|---|--:|--:|--:|--:|
| `.gz` | 0.237 s | **0.109 s** | | 17.0 → 15.4 MiB |
| `.tar.gz` | 0.237 s | **0.108 s** | | 14.9 → 14.4 MiB |
| `.deb` | 0.230 s | **0.087 s** | | |
| ZIP, DEFLATE | 0.230 s | **0.110 s** | 0.21 → 0.34 s | 3.7 → 14.5 MiB |
| ZIP, bzip2 | 0.955 s | **0.157 s** | 0.93 → 1.22 s | 9.8 → 82.5 MiB |
| 7z, DEFLATE | 0.226 s | **0.101 s** | 0.21 → 0.32 s | 3.6 → 16.7 MiB |
| 7z, bzip2 | 0.987 s | **0.178 s** | 0.96 → 1.17 s | 9.8 → 85.0 MiB |
| XAR, zlib | 0.338 s | **0.139 s** | 0.32 → 0.41 s | 3.5 → 14.4 MiB |

| `unwrap extract` | One core | Now |
|---|--:|--:|
| ZIP, DEFLATE | 0.257 s | **0.140 s** |
| ZIP, bzip2 | 0.974 s | **0.195 s** |
| 7z, DEFLATE | 0.242 s | **0.123 s** |
| 7z, bzip2 | 0.974 s | **0.202 s** |
| XAR, zlib | 0.384 s | **0.184 s** |

DEFLATE gets 4 to 5 tasks here, whatever the Mac has: finding the starts and putting pieces right is in order, and more wouldn't end sooner. bzip2's blocks are independent and take every core; its memory is a workspace of 3.6 MB and a block for each. XAR's two SHA-1 sums stay in order.

Not in the cache (`test` on a fresh clone of the archive each time, least and median of 7): ZIP 0.232, 0.233 → 0.099, 0.123 s; ZIP with bzip2 1.004, 1.025 → 0.236, 0.258; ZIP with xz (7-Zip's, a few blocks) 1.572, 1.615 → 0.946, 0.960; 7z 0.230, 0.231 → 0.103, 0.104; 7z with bzip2 1.019, 1.027 → 0.212, 0.283;
XAR 0.370, 0.407 → 0.211, 0.237; `.tar.gz` 0.241, 0.244 → 0.110, 0.140.

One core as before: an entry read by itself (`cat`, previews, an archive in an archive): these calls are synchronous and hand bytes to a pipe or a parser, and 212 MB would save 0.12 s. Deflate64, which the engine doesn't have. A read, not mapped, file (external disks, network volumes), where the disk is mostly the limit.

## 2026-12-29: `ParallelInflater` (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

One raw DEFLATE stream without flushes on several threads, for images: speeds in `../BytesImage/RESULTS.md`, "Several threads"; no rows of its own here. The usual symbol loops' machine code is as it was but for one branch's direction; the 121 rows with thresholds are unchanged. Three gates: the loop that
notes matches, `MatchNotes.replay`, and `BlockSearch.candidate` are vectors or words without calls.

## 2026-12-29: DEFLATE in steps keeps the table of pairs (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Found by BytesImage, which decodes PNGs in steps. A step's end left little room, `MessageTables.isWorthPairs` saw a small rest and built the table without pairs, and the whole block after it was decoded with that: with the 32,767-literal blocks of
photo files up to 80% was lost (steps of 96 KB over the suite's photos: 445 → 493 million pixels a second, 502 in one call). Now little room counts only if the stream's end is known to be near, or there's little input.

| `Counts:Inflate_literals_in_steps_of_…` (zlib's level 6: blocks of 16,383) | Cycles before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| 64 KB | 22.35 M | 21.61 M (−3.3%) | 51.25 M | 50.27 M (−1.9%) |
| 192 KB | 21.76 M | 21.50 M (−1.2%) | 50.04 M | 49.71 M (−0.7%) |

No other row's threshold moved (119 of 119 passed). Both rows have thresholds.

## 2026-12-28: DEFLATE tables whose entries stand for two symbols, for both decoders (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 14–39, other agents building: cycles, instructions and allocations are the firm numbers)

An entry of the literal table can now be two literals, or a literal and the length after it (libdeflate 1.27's design): most of the mispredicted branches were on which
of the two comes next. The table's root is up to 12 bits then (its longest code, if that's shorter), and the pairs are added while the table doubles. The general decoder
(DEFLATE, Deflate64, StuffIt X's) and the message decoder read headers and build tables with the same code (`MessageTables`); the general one had its own, slower for small blocks.

Old and new in one process (the old sources as a module of their own), raw DEFLATE from zlib at level 6, the least of nine rounds, cycles and instructions a byte of output:

| Input (compressed to) | Message decoder, before | now | General decoder, before | now | libdeflate |
|---|---:|---:|---:|---:|---:|
| JSON messages, 1 MB (17%) | 1.624, 3.645 | 1.244 (−23%), 3.802 | 1.685, 3.495 | 1.253 (−26%), 3.554 | 1.152, 3.831 |
| 16 KB (22%) | 1.708, 5.487 | 1.614 (−6%), 6.264 | 1.910, 5.706 | 1.599 (−16%), 6.042 | 1.550, 6.196 |
| 1 KB (38%) | 6.279, 20.19 | 6.082 (−3%), 19.80 | 8.438, 26.47 | 5.987 (−29%), 20.40 | 5.575, 18.95 |
| 250 B (67%) | 17.33, 59.05 | 16.25 (−6%), 54.84 | 25.61, 82.91 | 15.79 (−38%), 57.84 | 14.37, 51.46 |
| twitter.json (8%) | 0.766, 1.786 | 0.736 (−4%), 1.914 | 0.793, 1.764 | 0.711 (−10%), 1.835 | 0.680, 1.805 |
| citm_catalog.json (2%) | 0.219, 0.824 | 0.222 (+1%), 0.875 | 0.238, 0.805 | 0.224 (−6%), 0.843 | 0.199, 0.757 |
| canada.json (26%) | 2.228, 5.772 | 1.639 (−26%), 6.089 | 2.388, 5.514 | 1.675 (−30%), 5.674 | 1.611, 6.265 |
| gsoc-2018.json (31%) | 2.693, 6.231 | 2.249 (−16%), 6.689 | 2.810, 6.011 | 2.263 (−19%), 6.293 | 2.174, 6.810 |
| dickens (37%) | 3.109, 7.837 | 2.514 (−19%), 8.409 | 3.286, 7.490 | 2.543 (−23%), 7.856 | 2.451, 8.601 |
| mozilla (63%) | 4.309, 8.590 | 4.288 (0), 9.310 | 4.319, 8.902 | 4.279 (−1%), 9.227 | 4.214, 9.851 |
| samba (31%) | 2.576, 5.581 | 2.375 (−8%), 6.027 | 2.632, 5.523 | 2.377 (−10%), 5.776 | 2.291, 6.188 |
| xml (14%) | 1.364, 3.089 | 1.119 (−18%), 3.286 | 1.410, 2.962 | 1.129 (−20%), 3.081 | 1.015, 3.243 |
| x-ray (67%) | 5.738, 13.55 | 4.994 (−13%), 13.55 | 5.964, 13.29 | 5.017 (−16%), 12.81 | 4.709, 13.49 |
| JSON, flushed every 256 B | 1.953, 4.851 | 1.978 (+1%), 5.397 | 2.121, 5.120 | 2.078 (−2%), 5.475 | 1.788, 4.770 |
| every 1 KB | 3.992, 12.35 | 3.697 (−7%), 11.37 | 6.766, 17.22 | 3.714 (−45%), 11.19 | 5.396, 18.97 |
| every 4 KB | 2.270, 5.972 | 2.204 (−3%), 6.069 | 3.006, 7.159 | 2.207 (−27%), 5.836 | 2.204, 7.693 |
| every 16 KB | 1.793, 4.234 | 1.509 (−16%), 4.844 | 2.006, 4.407 | 1.515 (−24%), 4.598 | 1.401, 4.732 |
| dickens, flushed every 256 B | 5.244, 15.21 | 4.993 (−5%), 15.05 | 7.859, 18.92 | 5.105 (−35%), 14.81 | 8.091, 26.82 |
| every 1 KB | 6.208, 18.52 | 5.971 (−4%), 18.00 | 9.369, 23.50 | 5.989 (−36%), 17.51 | 7.007, 24.71 |
| every 4 KB | 3.969, 10.90 | 3.921 (−1%), 11.51 | 4.799, 11.98 | 3.943 (−18%), 10.97 | 3.587, 12.67 |
| every 16 KB | 3.310, 8.559 | 2.801 (−15%), 9.546 | 3.617, 8.522 | 2.833 (−22%), 8.997 | 2.692, 9.461 |
| Dynamic blocks of one byte each | 1,058, 5,290 | 729 (−31%), 4,014 | 3,162, 7,341 | 731 (−77%), 4,006 | 1,531, 6,363 |

More instructions and fewer cycles: what went is mispredictions. (Between runs of this table cycles move by up to 1%, those of the smallest rows by 3%.)

**When a block gets such a table.** It takes 2,500–3,000 cycles more to make (about 1 µs), and nobody knows a block's size before its end. All blocks with it: the 2 KB message
4.11 → 5.33 cycles a byte, JSON flushed every 1 KB 3.99 → 6.66, dickens flushed every 1 KB 6.20 → 8.39. None: the 1 MB message stays at 1.625 and dickens at 3.117, so the
gain is the pairs' alone. Even at about 2 KB of input and 8–12 KB of output. So (`MessageTables.isWorthPairs`): there's room for 8 KB, and the stream's last block had 8 KB (with 256 bytes of input
left), or it's the first and there are 2 KB of input. A stream given in small pieces, or room under 8 KB, gets plain tables.

**Memory.** The general decoder holds 20 KB of tables (25 KB before: its fixed ones are shared now). A message decoder has 9 KB as before, 20 KB from its first large block on, and
gives them back in `releaseMemory()`: 52 KB at most with the history (41 before), and as little as before while idle. No allocation per message or block.

**Checked.** 270,000 random streams of all three variants (complete codes of every shape, zlib's, flushed; valid, cut, and corrupted) in 4.7 million calls with random room and cuts, old against new: the same bytes, counts,
statuses, and errors, but for one call: a message with an invalid code in its last 15 bits says `invalidValue` from the fast loop and `insufficientData` from the careful one, before too, and the fast loop
now stops 295 bytes before the room's end, not 293 (with the old one at 295, that seed has no difference). The DEFLATE, gzip, MSZIP, message, and parallel suites are clean under AddressSanitizer.
HTTPBytes' three deflate `Counts:` rows need 2.0–4.5% fewer instructions, its `Held:` rows are unchanged.

What mattered in the loop: a length's base less 3 fits in the byte beside the literal, so both kinds of entry are read alike; the number of literals sits in the entry's ignored bits 6 and 7, so output moves by
one `ubfx` and one `add`; and the check that a distance isn't before the output's start comes after the next lookup, since before it LLVM kept a masked shift amount from the earlier block (an `and` in the chain everything waits for: 4% on the general decoder).

## 2026-12-28: no limit on context switches where nothing waits

The 26 `Allocations:` rows that decode on one thread had `contextSwitches: 0` among their thresholds. That counts how often the scheduler took the core away for somebody else, not anything a decoder does: of
eight checks three failed on 1 to 4 of them (2026-12-22, below), in other rows each time. The limit was wrong, not met by raising it: the metric is gone from those rows. Mallocs and system calls stay at 0, and a decoder that
waited would need one of the latter. The parallel rows, where switches say something, report them as before (they never had a limit).

## 2026-12-27: decoders that stage their input, fed in pieces (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`Counts:Pieces_512_*` and `Counts:Pieces_65536_*` (BytesCompression): the stream's first megabyte, given 512 bytes or 64 KB a call. Million instructions; 0 mallocs in every
row, resets included. "Now" has RAR4's guarded slack, `InputStaging`, and `StagedDecoder`, whose latch still kept the error then
(a `Bool` in the end), 7z's PPMd in it too. Its final form was checked against these rows' thresholds: no instruction or malloc count is over.

| Decoder | 512 B, before | now | 64 KB, before | now |
|---|---:|---:|---:|---:|
| RAR5 | 47.88 | 48.04 (+0.33%) | 45.65 | 45.61 (−0.08%) |
| RAR 2.9, LZ | 33.16 | 33.12 (−0.13%) | 30.63 | 30.65 (+0.09%) |
| RAR 2.9, PPMd | 202.9 | 203.2 (+0.13%) | 202.6 | 202.6 (0) |
| RAR 2.0, audio | 37.81 | 37.83 (+0.05%) | 37.08 | 37.09 (+0.03%) |
| 7z's PPMd | 2,266 | 2,259 (−0.32%) | 2,267 | 2,259 (−0.36%) |
| StuffIt 13 | 25.66 | 25.67 (+0.04%) | 24.28 | 24.30 (+0.06%) |
| Arsenic | 136.3 | 136.2 (−0.04%) | 135.8 | 135.9 (+0.07%) |
| Brimstone | 751.2 | 751.3 (+0.01%) | 754.4 | 751.4 (−0.40%) |
| Cyanide | 1,396 | 1,396 (+0.02%) | 690.4 | 691.0 (+0.08%) |
| Iron | 1,145 | 1,145 (+0.02%) | 636.2 | 636.4 (+0.03%) |
| Darkhorse | 199.5 | 199.8 (+0.11%) | 166.3 | 166.2 (−0.10%) |

Cyanide and Iron take twice the instructions in pieces of 512 bytes, before and after. Probably because their steps want 512 bytes staged past the position, which such
pieces rarely leave. Not looked into.

## 2026-12-27: messages, for WebSocket's permessage-deflate (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 17–41, other agents building: instructions and sizes are the firm numbers)

`DeflateMessageEncoder` and `DeflateMessageDecoder` (RFC 7692): one of each a connection, a message a call or in pieces, with the history kept between
messages ("history", context takeover) or each on its own ("alone"). Baselines `msgs-before` → `msgs-after`: no instruction count of the existing
Deflate, Inflate, and Inflate64 rows went up.

JSON-like messages (`MessageInputs.json`: trades, chat lines, presence), up to 2,000 a size, by one loop in one process: mean size, the least time of seven rounds a
message, and instructions. zlib is Apple's, zlib-ng 2.3.3 Homebrew's, zlib-rs 0.6.10 built from its crate, libdeflate the package's. The three zlibs are used as WebSocket
libraries use them: a stream a direction, `memLevel` 8, `Z_SYNC_FLUSH`, and `deflateReset` after each message that stands alone (it clears the hash table: most of a
small message's time). libdeflate has no streams, so only messages alone, whose final block RFC 7692 has followed by a byte.

Encoding (the number is the level):

| Message | Bytes 1 | Bytes 3 | zlib 1 | zlib 3 | zlib-ng 1 | zlib-rs 1 | libdeflate 1 |
|---|---|---|---|---|---|---|---|
| 16 B, alone | 18 B, 28.0 ns, 628 | 18 B, 33.3 ns, 720 | 18 B, 2.13 µs, 24.0 K | 18 B, 2.14 µs, 24.0 K | 18 B, 1.38 µs, 12.1 K | 18 B, 1.79 µs, 14.5 K | 22 B, 5.90 ns, 110 |
| 64 B, alone | 60.8 B, 121 ns, 2125 | 60.8 B, 156 ns, 2653 | 60.7 B, 4.29 µs, 38.7 K | 60.7 B, 4.35 µs, 38.7 K | 65 B, 2.24 µs, 17.7 K | 65 B, 2.54 µs, 20.3 K | 63.8 B, 4.72 µs, 41.0 K |
| 125 B, alone | 97 B, 1.59 µs, 20.9 K | 96.6 B, 1.74 µs, 22.4 K | 97.9 B, 6.60 µs, 52.9 K | 97.9 B, 6.67 µs, 52.9 K | 106 B, 2.59 µs, 22.6 K | 106 B, 2.79 µs, 25.3 K | 99.5 B, 5.06 µs, 45.6 K |
| 250 B, alone | 155 B, 2.35 µs, 28.7 K | 154 B, 2.70 µs, 32.2 K | 156 B, 9.22 µs, 71.6 K | 156 B, 9.28 µs, 71.7 K | 181 B, 3.29 µs, 31.0 K | 181 B, 3.29 µs, 34.1 K | 156 B, 5.56 µs, 51.8 K |
| 1 KB, alone | 410 B, 4.91 µs, 54.5 K | 398 B, 7.48 µs, 72.4 K | 421 B, 15.5 µs, 115 K | 411 B, 15.7 µs, 116 K | 512 B, 4.70 µs, 46.9 K | 512 B, 4.77 µs, 51.9 K | 410 B, 7.60 µs, 75.0 K |
| 4 KB, alone | 1182 B, 13.3 µs, 138 K | 1108 B, 28.0 µs, 241 K | 1236 B, 29.5 µs, 233 K | 1178 B, 32.4 µs, 239 K | 1526 B, 11.7 µs, 104 K | 1526 B, 11.8 µs, 116 K | 1174 B, 15.3 µs, 151 K |
| 16 KB, alone | 3980 B, 47.9 µs, 464 K | 3550 B, 126 µs, 981 K | 4256 B, 78.1 µs, 652 K | 3847 B, 97.2 µs, 684 K | 5285 B, 38.4 µs, 309 K | 5285 B, 37.5 µs, 346 K | 3946 B, 44.8 µs, 442 K |
| 1 MB, alone | 229.2 KB, 3.06 ms, 28.3 M | 198.5 KB, 8.61 ms, 67.8 M | 246.4 KB, 4.78 ms, 48.1 M | 205.8 KB, 6.83 ms, 52.4 M | 307.0 KB, 2.50 ms, 16.9 M | 307.0 KB, 2.35 ms, 19.2 M | 225.6 KB, 2.61 ms, 25.5 M |
| 16 B, history | 4.9 B, 36.9 ns, 676 | 4.1 B, 63.7 ns, 989 | 5.4 B, 1.08 µs, 13.3 K | 4 B, 1.04 µs, 12.7 K | 5.4 B, 70.8 ns, 988 | 5.4 B, 74.3 ns, 1221 | – |
| 64 B, history | 18.1 B, 136 ns, 1555 | 16.2 B, 285 ns, 2864 | 19.1 B, 1.81 µs, 18.3 K | 15.6 B, 1.79 µs, 17.6 K | 19.6 B, 196 ns, 2022 | 19.6 B, 193 ns, 2414 | – |
| 125 B, history | 35.2 B, 308 ns, 2801 | 31.3 B, 607 ns, 5586 | 37.2 B, 2.63 µs, 23.8 K | 30.8 B, 2.62 µs, 22.7 K | 38.4 B, 392 ns, 3467 | 38.4 B, 360 ns, 4061 | – |
| 250 B, history | 70.1 B, 619 ns, 5291 | 62.9 B, 1.25 µs, 11.1 K | 74.2 B, 3.89 µs, 33.4 K | 62.2 B, 4.17 µs, 32.2 K | 76.1 B, 755 ns, 6322 | 76.1 B, 701 ns, 7323 | – |
| 1 KB, history | 254 B, 4.33 µs, 44.7 K | 225 B, 9.69 µs, 83.5 K | 273 B, 9.13 µs, 79.8 K | 230 B, 11.1 µs, 82.1 K | 309 B, 2.66 µs, 19.0 K | 309 B, 2.46 µs, 21.7 K | – |
| 4 KB, history | 941 B, 13.1 µs, 131 K | 823 B, 35.0 µs, 287 K | 1013 B, 23.8 µs, 226 K | 850 B, 32.9 µs, 242 K | 1227 B, 10.1 µs, 68.2 K | 1227 B, 9.35 µs, 77.7 K | – |
| 16 KB, history | 3710 B, 50.9 µs, 489 K | 3232 B, 137 µs, 1.11 M | 3961 B, 78.8 µs, 793 K | 3316 B, 117 µs, 860 K | 4908 B, 39.4 µs, 265 K | 4908 B, 37.0 µs, 302 K | – |
| 1 MB, history | 229.0 KB, 3.07 ms, 28.4 M | 198.3 KB, 8.37 ms, 68.0 M | 246.0 KB, 4.66 ms, 48.4 M | 205.3 KB, 6.89 ms, 52.8 M | 306.7 KB, 2.48 ms, 16.9 M | 306.7 KB, 2.35 ms, 19.2 M | – |

Decoding what zlib writes at level 6:

| Message | Bytes | zlib | zlib-ng | zlib-rs | libdeflate |
|---|---|---|---|---|---|
| 16 B, alone | 56.4 ns, 802 | 186 ns, 2391 | 137 ns, 1913 | 98.8 ns, 1653 | 41.2 ns, 662 |
| 64 B, alone | 221 ns, 2215 | 480 ns, 5115 | 436 ns, 3738 | 318 ns, 3659 | 342 ns, 3468 |
| 125 B, alone | 937 ns, 8855 | 1.52 µs, 12.6 K | 1.58 µs, 10.8 K | 1.15 µs, 11.4 K | 1.05 µs, 10.3 K |
| 250 B, alone | 1.50 µs, 13.9 K | 2.35 µs, 18.7 K | 2.49 µs, 16.6 K | 1.82 µs, 18.6 K | 1.35 µs, 12.4 K |
| 1 KB, alone | 2.48 µs, 20.8 K | 3.45 µs, 26.9 K | 3.89 µs, 26.3 K | 3.35 µs, 32.6 K | 2.31 µs, 19.3 K |
| 4 KB, alone | 4.87 µs, 36.8 K | 6.17 µs, 49.1 K | 7.78 µs, 51.5 K | 7.01 µs, 67.3 K | 4.71 µs, 38.2 K |
| 16 KB, alone | 12.4 µs, 88.3 K | 14.9 µs, 123 K | 20.3 µs, 119 K | 18.3 µs, 160 K | 10.5 µs, 100 K |
| 1 MB, alone | 560 µs, 3.82 M | 627 µs, 5.35 M | 886 µs, 4.83 M | 796 µs, 6.65 M | 384 µs, 4.02 M |
| 16 B, history | 33.2 ns, 754 | 53.1 ns, 949 | 50.8 ns, 865 | 46.4 ns, 942 | – |
| 64 B, history | 69.0 ns, 1016 | 164 ns, 1822 | 147 ns, 1611 | 105 ns, 1467 | – |
| 125 B, history | 121 ns, 1387 | 327 ns, 3111 | 242 ns, 2270 | 182 ns, 1994 | – |
| 250 B, history | 224 ns, 2150 | 481 ns, 4209 | 401 ns, 3146 | 324 ns, 2880 | – |
| 1 KB, history | 1.69 µs, 15.8 K | 2.56 µs, 19.7 K | 2.85 µs, 19.3 K | 2.11 µs, 19.4 K | – |
| 4 KB, history | 4.11 µs, 33.2 K | 5.04 µs, 37.1 K | 6.64 µs, 42.8 K | 5.65 µs, 45.5 K | – |
| 16 KB, history | 14.4 µs, 97.9 K | 14.9 µs, 103 K | 21.7 µs, 120 K | 18.6 µs, 137 K | – |
| 1 MB, history | 562 µs, 3.85 M | 608 µs, 5.33 M | 887 µs, 4.83 M | 798 µs, 6.63 M | – |

Where we're behind: libdeflate stores 16 bytes (22 B for 18) in 6 ns; zlib-ng and zlib-rs at level 1 are faster from 1 KB on (one probe a position), with
messages 22–34% larger; libdeflate's level 1 is 8–15% faster from 16 KB on, and its decoder from 250 B on (at 1 MB
as many instructions, but 1.4 times the speed). At level 3 with history, zlib 3 makes 16–250 B messages 1–4% smaller, in 3–16 times the time.

What made the difference:

- **Nothing is cleared.** The match finder's 16-bit positions are virtual and run on from message to message; one at or below a floor belongs to an earlier message. They
  are moved down once in 32 KB of messages.
- **Small messages are written as they're parsed**, with the fixed codes (up to 100 bytes alone, 256 with history), literals eight at a time: their fixed codes are
  `0x30 + literal` with the bits reversed, one addition and `rbit`, `rev` for eight.
- **Alone, a short message hashes 3 bytes**, not 4: 64 B went from 64.9 to 60.8 B, 125 B from 106 to 100 B, and with a dynamic code from 100 bytes on to 97 B.
- **A dynamic block's codes are built over its used symbols** (`MessageCodes`), not over the 316 of the alphabets several times: a 125 B message from 35.4 K to
  21.3 K instructions, 1 KB from 70.9 K to 58.6 K. The decoder's tables likewise (`MessageTables`): 125 B from 11.1 K to 8.9 K, 1415 to 940 ns.
- **Level 1 enters every other position of a match**: 7–17% fewer instructions from 1 KB on, for sizes 0.3–0.9% larger.

Tried and dropped: a root of 9 bits for short blocks and 11 for long ones (no difference to 10).

Memory of a connection, in bytes allocated (`allocatedByteCount`; `holdsLittleMemory` checks them):

| | Before its first message | Small messages, alone | Any message, alone | With history | Released, idle |
|---|--:|--:|--:|--:|--:|
| Encoder | 0 KB | 32 KB | 52 KB | 92 KB (60 KB besides the window) | 0 KB |
| Decoder | 0.4 KB | 0.4 KB | 9 KB | 41 KB | 32 KB, or 0.4 KB without history |

A warm connection allocates nothing, whatever the message (`Allocations:Message_*`). zlib's encoder takes some 260 KB at `memLevel` 8.

## 2026-12-26: Zstandard's copies into a wrapped window (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7–8)

A streaming window holds little more than its own size, so once it has wrapped, matches into its older segment, and sequences near its end, take
`executeCarefully`, which copied with `memmove` (6% of the samples on `silesia19.tar.zst`). Literals and the older segment's bytes are now copied in 16-byte steps where 32
bytes of room follow; the proof that the bytes written past a copy's end are out of every match's reach is beside the code.

`unwrap test` of the Silesia corpus' tar, one frame, seven alternated runs, the least of each (about 23 M instructions and 10 M cycles are the shell's):

| | Cycles, before | After | `zstd -t` | Instructions, before | After | `zstd -t` |
|---|--:|--:|--:|--:|--:|--:|
| Level 3, 64 KiB window | 615 M | **614 M** | 647 M | 2,165 M | **2,164 M** | 2,248 M |
| Level 3, 256 KiB window | 674 M | **622 M** (−8%) | 658 M | 2,287 M | **2,232 M** | 2,291 M |
| Level 3 | 634 M | **605 M** (−5%) | 640 M | 2,210 M | **2,176 M** | 2,268 M |
| Level 19 | 654 M | **638 M** (−2%) | 661 M | 2,128 M | **2,081 M** | 2,159 M |

`copiesInAWrappedWindowKeepWhatMatchesReach`: windows of 1 KiB and up that wrap at every offset near the least distance the proof needs, checked against
what the sequences say. It passes with `memmove` too, and fails when the window's room is 32 bytes less.

## 2026-12-25: LZMA's literals start before the byte before them ends (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

LZMA was level with or 3–7% behind 7-Zip 26.06's assembly loop. Cycles a byte in a probe of the old and new loops side by side, one core:

| | Before | After |
|---|--:|--:|
| Text | 26.0 | **22.3** (−14%) |
| Random bytes | 82 | **72** (−12%) |
| Programs | **10.5** | 10.7 (+2%) |

Whole archives (`Native7z/RESULTS.md`, same date): 0.93–0.97 of `7zz`'s speed before, 1.02–1.05 now.

- The range decoder is one chain: shift, multiply, subtract, select, about 6 cycles a bit, and nothing else matters while it's the longest. What was on it and needn't be:
  - The next literal's tree is chosen by the last byte's three high bits (lc 3), which are known after its third bit. Taken there, the next tree's address doesn't wait for the last five.
  - After a match, the byte before the next literal is read from where the match was copied from, not from what was just stored.
  - Whether to normalize is a branch at the next step's start (taken once in several bits, and predicted), not a select on the chain.
- LLVM folded `code - bound` back into the comparison and made it wait for the select. An empty `asm` statement (`optimizerBarrier`, Bytes) hides the value: no instruction, one cycle a bit.
- No gain, not kept: trees unrolled bit by bit, normalizing after every bit, a first copy of 32 bytes, the state by `max`.
- `Decompressor.decompressStart(_:count:into:)`: the first bytes of a raw LZMA2 or Brotli stream, without the 2 MiB (a chunk) or 256 KiB (the window's room) the other calls decode at
  least, 1.4 to 1.7 ms. Native7z looks at the start of every block a filter follows: 48 ms before anything was decoded in an archive of 36 Brotli chunks, whose whole test went from
  97 to 49 ms.

## 2026-12-25: `X86Calls` finds opcodes for 7z too (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7–17 from another agent: counts only)

`X86Calls.next` (E8, E9) and `nextBranch` (0F 8x too) are public, for Native7z; RAR's and LZX's `forEach` goes from one `next` to the next. E8 and E9 are
one masked comparison, and the lane comes from `nibbleMask` (`shrn`) instead of `any` and `bitmask`. Instructions a byte of the two filters over
the old scan and the new, in one program, on 48 MB of x86_64 system programs in 32 KB pieces (the same output):

| | Before | After |
|---|--:|--:|
| RAR E8 | 1.53 | 1.26 |
| RAR E8E9 | 1.61 | 1.30 |
| LZX | 1.09 | 0.81 |

In 64-byte, 4 KB, and 256 KB pieces: 18 to 26% fewer each. Gates for both searches; the two that were there hold.

## 2026-12-22: Compact Pro (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 20–60 from other agents: counts)

`CompactProDecoder`, reached as `.stuffIt(.compactPro(.lzh))` and `.stuffIt(.compactPro(.runs))`: 8 KiB LZ77 with three static codes a block, then `81 82`
runs, which are found and copied by Bytes' `append(copying:upTo:)`. A lookup of 11 bits holds both kinds of symbol, literals and match lengths, the bit
that tells them apart first; its two halves are built as `CanonicalCode`s. The format, and how it was checked: `NativeStuffIt/RESULTS.md`.

| Row (the `compactpro-archives` set) | Decoded | Instructions | Mallocs | System calls |
|---|--:|--:|--:|--:|
| Compact Pro LZH decode | 2,454,499 bytes, 174 forks | 38 M (15.5 a byte, CRC-32 included) | 0 | 0 |
| Compact Pro runs decode | 2,373 bytes, 9 forks | 11 K | 0 | 0 |

The symbol loop keeps one pointer to its tables: passing each code's view cost 3% more instructions over 36.5 MB of real forks (648 → 627 M, whole
process). No time was compared here: the machine was busy.

## 2026-12-22: ZIP's old methods, Shrink, Reduce, and Implode (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load 20–115: counts are the firm numbers)

`PKZIPDecoder` decodes methods 1–6, behind `DecompressionFormat.pkzip(PKZIPCoding, decodedSize:)` and `DecompressionFormat(zipMethod:uncompressedSize:flags:)`.
One type, three engines (`PKZIPDecoder+Shrink.swift`, `+Reduce.swift`, `+Implode.swift`) over `SlidingOutput`'s 64 KiB window: all three read least
significant bit first, need the stated size (nothing marks the end), and take what's before the stream for zeros.

| Row (hwzip's archives, CRC-32 included) | Instructions a byte | Cycles a byte | Mallocs, system calls |
|---|---:|---:|---:|
| Shrink, text / binary | 25.0 / 31.5 | 4.3 / 5.2 | 0 |
| Reduce 1, text / binary | 20.2 / 16.9 | 9.7 / 8.2 | 0 |
| Reduce 4, text / binary | 16.3 / 14.7 | 8.4 / 7.3 | 0 |
| Implode 4 KiB, 2 codes, text / binary | 8.2 / 6.4 | 4.0 / 2.5 | 0 |
| Implode 8 KiB, 3 codes, text / binary | 10.0 / 8.4 | 7.2 / 5.5 | 0 |

What mattered:

- **Shrink's strings are written from their end, 8 bytes a store.** An entry holds its string's last 1–8 bytes and the code of the string without them, so a
  string of 8 or fewer takes one load and one store. Nothing refers to the output, so there's no history to keep (positions would need all of it).
- **The next string is in the table before it's known**, as if the next code's string started as this one: right when that code is its own (`KwKwK`), and
  otherwise one byte is stored again. No branch, and no case for it.
- **Clearing the table without a branch: 1.7 to 1.9 times as fast overall** (438 → 824 MB/s on text, 392 → 651 on binary). Which strings go is as good as random;
  guessing took more than half of all of Shrink's time. That way looks at all 8,192 codes, so it's for a clear after
  512 strings or more, every encoder's. After fewer, `clearFew` keeps a bit for each code and a count of each prefix's strings, and does 128 words of work and a little for
  each string added and taken away: 1 MB of clears went from 38.4 to 1.36 G instructions (7.4 to 0.29 G cycles), and the review's `clears.zip` (4 MiB) from 12.7 s to 0.33.
  Ordinary data costs what it did (4.3 and 5.2 cycles a byte; 3% more instructions). Used for every clear, the bits took 60% more cycles. A call returns after 1 MiB of input
  that decodes to nothing.
- **Reduce with a branch: 15% fewer cycles** (9.9 → 8.4 a byte, level 4 on text) for 11% more instructions. A follower then waits only for its entry; choosing by mask made
  every byte wait for the bits too. The opposite of the clear: here the guess is mostly right.

**What the format is where descriptions differ**, each checked with streams made for it, read by `unzip` 6.0 and 7-Zip 26.06 as here (and by hwzip 2.4):

- After a partial clear, the string before may be gone. The next one added then has a prefix that isn't in the table, and stands for nothing until something else is
  added at that code; added at its prefix's own code, it never does, and is never cleared. `unar` fails on these and on long streams with them; `unzip` reads
  these but not all of hwzip's long ones (`zip-legacy/readers.tsv`), which 7-Zip reads, as does this.
- A Reduce match of 3 bytes at a distance of 256 or less can't be written: its first byte would be 0, which is a literal 144.
- **PKZIP 1.01 and 1.02 count Implode's lengths from the wrong minimum**: 3 for an 8 KiB window, not for a literal code (hwzip's article, from Jason Summers).
  The archive doesn't say. Only streams with one of the two flags differ. With the wrong minimum most fail or end before their input does, but not all: 39 of 2,000 texts of 40
  bytes ended in the same byte (the review's finding; the first version went by that). So it's a coding of its own here (`hasPKZIP101Lengths`), and NativeZip tries it when an entry
  fails or its CRC-32 is wrong, and takes it only if the CRC-32 is then right. `unzip`, 7-Zip, and `unar` fail on these. A stream decoded a
  piece at a time (in ZIP: past 1 MiB, encrypted, or cut by a split archive) can't be tried again: it's read by the specification, and fails. No real archive of
  1.01's was at hand: the ones tested are ours, which hwzip reads.

Whole processes over 21 MB, one run each on a loaded machine, for scale only (the coordinator's `compare-cli` has the comparison): Implode with 3 codes, `unzip -p` 177 ms,
`7zz e -so -mmt=1` 152, `unar` 387, hwzip 151; the decoder here takes 42 ms of CPU. Shrink text: 508, 349, fails, 192; here 26. Reduce: only hwzip reads it, 156; here 49.

Compared with the original files through NativeZip (`PKZIPMethodTests`, bulk set included): all 72 single-entry archives of the zip-legacy set and `mixed.zip`'s nine entries (0 bytes to 21 MB, every level, window, and number of codes).

## 2026-12-22 (later): Brotli's fast loop on `BitRegister`, LZX's and RAR 2.0's next entry ahead of the refill (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load 6–20; baselines `r2-before` → `r2-after`)

**Brotli: 9–14% fewer instructions past 100 KB, about 5% at 1.6 KB, and 0–3% fewer cycles.** The fast command loop reads through a
`BitRegister` with unchecked refills instead of `BitBuffer`, whose every refill checked for the input's end: its 14 calls to the slow refill are
gone, and the loop is 1,118 → 741 instructions.

| Row | Instructions | |
|---|--:|--:|
| decode q5 dickens (9.7 MB), one call | 283 → 245 M | −13.4% |
| decode q11 dickens (9.7 MB), one call | 220 → 191 M | −13.2% |
| decode q5 Main.js (3.8 MB), streaming 4 KB | 59 → 51 M | −13.6% |
| decode q11 x-ray (8.1 MB), one call | 442 → 392 M | −11.3% |
| decode q5 JSON (119 KB), one call | 1,424 → 1,270 K | −10.8% |
| decode q5, q11 JSON (1.6 KB), one call (whole processes, below) | 48.6 → 46.2, 60.6 → 57.5 K | −5% |
| Pipeline TLS + brotli receive Main.js (3.8 MB) | 78 → 70 M | −10.3% |

| Whole process, interleaved, minimums of 7 | Instructions | Cycles |
|---|--:|--:|
| 100 MB of text, once (output summed) | 3.59 → 3.20 G | 1.010 → 1.009 G |
| q11 dickens × 5 | 1.207 → 1.060 G | 360 → 344 M |
| q11 x-ray × 7 | 3.19 → 2.84 G | 1.053 → 1.045 G |
| q11 JSON (1.6 KB) × 36,585 | 2.22 → 2.10 G | 542 → 538 M |

- **The margin.** Unchecked refills need the input's end to be out of reach. The first form kept 192 bits after the literals instead of 128 and worked,
  but the loop then left the last 8 bytes more to the careful loop: 2% more cycles on 1.6 KB streams. The refill between a code and its extra bits was never
  needed (15 + 24 bits, of the 56 a refill leaves), and without it 128 bits are enough: no refill's load ends more than 127 bits past the refill before
  it. `BrotliStream.literalMargin` has the proof, step by step.
- **Its tests**, `BrotliFastMarginTests`: streams written symbol by symbol (Google's decoder agrees with them), nearly every code 15 bits, block switches
  with 24 extra bits, cut at every byte, the input's end against an unreadable page; and random bits as commands. With that refill put back, or the margin at
  112, they crash. An address-sanitizer build (release) found nothing over the Brotli, LZX, and cabinet suites with their bulk tests, nor over every cut of three of
  Google's streams (290 B, 269 B, 13 KB), 15 trickle sizes, and 60,000 mutations, each input in an allocation of exactly its size.
- The unchecked decode has one form now, on the register; the careful loop keeps the checked one on `BitBuffer`, which reads up to the input's end.
- A gate holds the refills inline (`codegen-gates.tsv`: no call matching `[rR]efill` in `decodeCommandsFast`).

**LZX: 8–10% fewer cycles, 1.5–2.4% fewer instructions.**

| Whole process verifying, minimums of 7–9 | Instructions | Cycles |
|---|--:|--:|
| `lzx.cab` (89 MB of Silesia) | 1,336 → 1,304 M | 523 → 469 M |
| DirectX's 154 cabinets, one pass (87 LZX, 67 MSZIP) | 3,048 → 3,002 M | 1,555 → 1,431 M |
| `folders.cab` (LZX and MSZIP) × 5 | 1,611 → 1,579 M | 495 → 454 M |
| `Aug2009_d3dcsx_42_x86.cab` × 20 | 1,259 → 1,259 M | 660 → 662 M |

- **The next entry is looked up when a symbol's bits are consumed**, before the refill, as LHA's, RAR's, and DEFLATE's loops do: a match's 53 bits and the lookup's 11 are
  exactly the 64 a refill leaves. Alone it was −8% cycles but +2.5% instructions, as the loop's two conditions no longer shared a branch.
- **The loop in two stages**: until 6 bytes before the run's end, then a literal at a time, instead of asking at each literal whether there's room for
  three pairs. That, and testing a literal's kind by one mask, took the instructions below where they were. (The first form lost failures: a bad match after a literal that
  passed the stage's end went on into the next stage. `badMatches` and `offsetsPastTheWindow` caught it.)
- The last row is a cabinet whose blocks the predictors have learned (20 times over): nothing gained or lost there.

**RAR 2.0, the one loop of RAR's, LHA's, and DEFLATE's with both faults**: `decode20Run` refilled for each code and each field and looked nothing up ahead. A match takes at most 51 bits (codes
of 15 and 15, 5 and 16 extra), so one refill a symbol is enough, and the next lookup's 11 fit the 64. tmm030a1, 64 MB: 155 → 149 M instructions (−3.9%), 95 against 87
decodes a second (runs one after the other, so roughly); with CRC-32 193 → 188 M (baselines `r2-rar20-before` → `r2-rar20-after`). `DeflateDecoder`, `LHADecoder`,
`RAR4Decoder` for 2.9, and `RAR5Decoder` already look the next entry up before an unchecked refill, and no other hot loop reads through `BitBuffer` (DEFLATE's and Brotli's
careful loops, Zstandard's and LZFSE's table headers do). StuffIt's loops weren't looked at.

**The portable builds** change the same way: Brotli −4 to −15% in both, LZX equal in instructions on its two rows, no row up (baselines `r2-portable`, `r2-portable-no-c`). Every codegen gate passes. The `Allocations:` thresholds
all passed in one full check; of seven later checks of these codecs' rows, three failed, each time on 1 to 4 context switches in other rows (Quantum; MSZIP and RAR5; LZX), two of them
of decoders that weren't changed, with no malloc or system call: other work on the machine. Check them once more when it's quiet.

## 2026-12-22: LHA, and one table for RAR's, LZX's, and LHA's codes (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load)

`LHADecoder` (`-lh4-` to `-lh7-`, `-lhx-`, LHARK's `-lh7-`), `LArcDecoder` (`-lzs-`, `-lz5-`), and `LZHUFDecoder`, StuffIt's method 5 decoder
renamed: it is `-lh1-`. Behind `DecompressionFormat.lha(LHACoding, decodedSize:)`, through `ChunkedDecompressor` (whole files up to 1 MiB and
the static methods' larger ones straight into its buffers; `-lhx-`'s 1 MiB of history goes through the decoder's window). Rows with their CRC-16.

| Benchmark | Instructions | per byte | Time | Mallocs |
|---|---:|---:|---:|---:|
| LHA lh5 (Silesia, 88.4 MB) | 926 M | 10.5 | 111 ms | 0 |
| LHA lh7 (Silesia, 88.4 MB) | 802 M | 9.1 | 93 ms | 0 |
| LHA lh1 (Silesia, 15.5 MB) | 548 M | 35 | 73 ms | 0 |
| LHA lh5 (2,000 small files, 8.9 MB) | 188 M | 21 | 20 ms | 0 |
| lhasa's long files: lh5, lh7, lhx (1.24 MB each) | 5.50, 3.42, 3.64 M | 4.4, 2.8, 2.9 | 0.86, 0.27, 0.28 ms | 0 |
| lhasa's long files: LHARK (400 KB), lz5, lzs (1.24 MB) | 5.26, 7.41, 10 M | 13, 6.0, 8 | 0.41, 0.35, 0.46 ms | 0 |
| StuffIt 5 LZAH (482 KB) | 42.0 → 41 M | 85 | 6.9 → 6.2 ms | 0 |

(Whole processes for scale: bsdtar decodes the lh5 row in 2.26 G instructions, 7zz in 2.75 G: `NativeLha/RESULTS.md`.) The design's goal was 7
instructions a byte on lh5; it takes 10.5, in 4.6 cycles. Three literal lookups an iteration instead of two took 3% of the instructions and no
cycles; moving the long codes' search out of line cost 1% of them, and no cycles: those are the literal-or-match branch's. LZHUF's change is one refill a symbol without a test per bit (its code is at most 23 bits deep).

**`PairedCodeTable<Rules>`** is `RARCodeTable` made general: the longest code and what unassigned bits mean are constants of its type, so they fold
in functions that aren't inlined. The release object's 3,990 functions were the same before and after (disassembly compared as a multiset,
without names and addresses), so RAR's rows can't have moved; nor can CRC-64's and bzip2's by `CRCFold`'s move to Bytes, checked the same way.

## 2026-12-22: cabinets' codecs, LZX, Quantum, and MSZIP (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`CabinetDecoder` (`Sources/BytesCompression/Cabinet/`), a block at a time (`ARCHITECTURE.md` §6 says why there's no streaming form). Times under load
(10–18): provisional. Counts from `/usr/bin/time -l` on a driver that only decodes, a decode's share.

| Row | Instructions | Cycles | Time (p50) | Whole program: 7zz, cabextract (cycles) |
|---|--:|--:|--:|--:|
| `LZX decode` (d3dcsx_42 x86: 3.3 → 5.5 MB) | 59 M | 32 M | 8.7 ms | 95 M, 110 M |
| LZX, 89 MB of Silesia | 1.29 G | 0.51 G | | 0.72 G, 1.55 G |
| `MSZIP decode` (MDX1 archive, 4.2 MB) | 30 M | | 4.3 ms | 43 M, – |
| `Quantum decode` (generated, 1 MB) | 128 M | | 23 ms | |
| Quantum, 89 MB of Silesia | 6.1 G | 3.8 G | | 4.45 G, 6.21 G |

(7-Zip's and cabextract's figures are whole programs testing the same folders; cabextract's also computes MD5.) A decode
repeated is one the branch predictors have learned: a first pass over the 87 real LZX cabinets (164 MB) takes 1.17 G cycles, 7.1 a byte, and each later one 1.06 G. No mallocs and no system calls, resets
included (`Allocations:LZX_decode`, `Quantum_decode`, `MSZIP_decode`: limits 0). The `Portable` and no-C builds take the same cycles within 3% (MSZIP 11% more
instructions in `Portable`), so nothing was tuned for them.

What was tried:

- **LZX main table of 10, 11, 12 bits**, over the 87 real LZX cabinets: 6.81, 6.48–6.63, 6.44 G cycles. 11: 12 saves 1% for twice the memory.
- **Matches copied 32 bytes at once**: same counts, same cycles. Not kept.
- **Quantum's model search** as four sums instead of one chain of eight: −13% cycles; its two divisions by the total as one reciprocal, ready before the symbol is:
  −6%. What's left is a chain per symbol (a division by the range, the search, the renormalization) that nothing else can overlap.
- **RAR's E8 scan** moved to `X86Calls`, which LZX shares: the function is one instruction shorter (77 → 76), its gate unchanged.

Tests decode streams written symbol by symbol by encoders of their own (`Tests/CabinetTestArchives`), which 7-Zip and cabextract decode to the same bytes at
every window; all 154 of DirectX's cabinets decode to 7-Zip's bytes. Corrupted: 200,000 changed LZX and Quantum folders in the bulk set, no trap, no write past the
output.

## 2026-12-22: one closure for every decoder task (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

Every decoder task of a stream starts from one `ChildTaskBody` (`WorkerStarts`) instead of a closure of its own, and takes its
index from a counter (`Disk/RESULTS.md`, same date). Limits lowered, then checked in a second run (equal).

| `Allocations:Stream_*_parallel` | Limit before (small, 32 MiB) | After |
|---|--:|--:|
| bzip2 (4 MiB) | 55, 81 | **47, 73** |
| bzip2 (8 MiB) | 65 | **59** (within the check's tolerance, so it said "equal") |
| lz4 (8 MiB) | 71, 72 | **62, 64** |
| xz (8 MiB) | 83, 85 | **74, 75** |
| zstd (8 MiB) | 81, 81 | **73, 73** |

## 2026-12-21, night: a box fewer per decoder task (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

The block and stream decoders start their tasks from `withThrowingDiscardingTaskGroup` (nothing throws: `try?`). The
non-throwing group boxes each child's closure once more. The thresholds follow the counts down.

| `Allocations:Stream_*_parallel` | Threshold before (8, 32 MiB) | After |
|---|--:|--:|
| bzip2 | 73, 93 | **65, 81** |
| lz4 | 82, 84 | **71, 72** |
| xz | 95, 95 | **83, 85** |
| zstd | 92, 93 | **81, 81** |

## 2026-12-21: parallel streams, one slab per task (M3 Ultra 24P+8E, macOS 27.3, Xcode 27.3's Swift, load 5–14 from other agents: mallocs, instructions; times interleaved)

The parallel rows' thresholds had drifted above the best values earlier versions met. `Tools/allocations --history`
(events under `ParallelStreamSource`, divided by the run's 7 decodes) showed where they went, and all are now below
those bests:

| Row (mallocs per decode, p90) | Best before | Threshold before | After |
|---|--:|--:|--:|
| Allocations:Stream_lz4_parallel_1MiB | 52 | 52 | **43** |
| Allocations:Stream_lz4_parallel_8MiB / 32MiB | 99 / 101 | 100 / 103 | **82 / 84** |
| Allocations:Stream_xz_parallel_8MiB / 32MiB | 107 / 110 | 107 / 112 | **95 / 95** |
| Allocations:Stream_zstd_parallel_1MiB | 56 | 56 | **45** |
| Allocations:Stream_zstd_parallel_8MiB / 32MiB | 117 / 118 | 120 / 120 | **92 / 93** |
| Allocations:Stream_bzip2_parallel_4MiB | 63 | 63 | **55** |
| Allocations:Stream_bzip2_parallel_8MiB / 32MiB | 81 / 100 | 81 / 100 | **73 / 93** |

- **Task-allocator slabs.** Besides the slab each task is created with, a Zstandard decoder took 3 (its own frame of
  1,104 bytes, `nextJob`'s, `copyAssigned`'s), an LZ4 one 2, the emitter 3–4, and `run()`'s task 3. Each now calls
  BytesAsync's `reserveTaskStack()` first and takes one. `run()` is only that call and `runTasks()`: a frame made
  before the reservation takes a slab anyway.
- **The emitter's frame was 138 KB.** `emitUnits` held a `ChunkedDecompressor?` for the frames it decodes in order,
  which most streams have none of, and its decoders' tables are stored in the struct: a 138,656-byte malloc for every
  `.xz`, `.zst`, lzip and `.lz4` stream. It is a class now (`InlineDecoder`), made for the first such unit.
- **Structures, one malloc each a stream:** the queue of assigned units shares the ring's array (`RingEntry`), the
  read buffers are the slot pool's extra bytes rather than a storage of their own, and `StartedJobs` is a struct
  (`ParallelBlockDecoder`'s framed streams use it too).
- **What's left** (Zstandard, 10 decoders): 6 per decoder (task, its first slab, its reserved slab, two closure
  contexts, the codec's workspace), 5 for the emitter's task, 1 for `run()`'s slab, and about 25 for the source, its
  pools and queues, and the shape walk.
- **Not slower.** Instructions are unchanged on every row (32 MiB: zstd 141 M, lz4 117 M, xz 2,592 M, bzip2 2,038 M
  before and after). Old and new built side by side, three rounds alternated under load, p50 of each round in µs:

  | Stream source, parallel | Before | After |
  |---|--:|--:|
  | zstd 1 MiB | 185 / 181 / 181 | 182 / 179 / 181 |
  | zstd 8 MiB | 1,112 / 351 / 351 | 364 / 356 / 341 |
  | zstd 32 MiB | 1,431 / 1,046 / 1,035 | 946 / 1,004 / 975 |
  | lz4 1 MiB | 200 / 198 / 191 | 189 / 191 / 189 |
  | lz4 8 MiB | 943 / 962 / 919 | 913 / 898 / 909 |
  | lz4 32 MiB | 3,275 / 3,559 / 3,330 | 3,256 / 3,439 / 3,367 |
  | bzip2 4 MiB | 4,190 / 4,092 / 4,047 | 4,055 / 4,049 / 4,035 |
  | bzip2 8 MiB | 4,686 / 4,678 / 4,600 | 4,592 / 4,452 / 4,522 |
  | xz 8 MiB | 5,583 / 4,317 / 4,231 | 4,243 / 4,227 / 4,239 |

  The first round's 1,112, 1,431 and 5,583 are the load's.
- **Under heavy load the counts spread**: one run beside other agents' builds read p90s of 89 (lz4 8 MiB) and 97
  (zstd 32 MiB), with p50s of 83 and 94. The thresholds are the higher p90 of two calmer runs. The benchmark's
  tolerance (16 over the threshold) is unchanged, so a check fails only past that: compare the counts themselves.

## 2026-12-21: quiet wall times for the 2026-12-20 round (baseline `quiet-1221`; M3 Ultra 24P+8E, macOS 27.3, Xcode 27.3's Swift; idle machine, load under 3, no other agent)

The round's items measured instructions under load and left wall times for a quiet pass. Old binaries of bzip2's and Brotli's decoders weren't
kept and can't be built beside the new from one tree, so those rows compare one quiet run of today's code with the
saved baselines, which are **separate runs under load**: rows whose code didn't change read 8–12% faster quiet, so
only differences well beyond that mean anything. Brotli quality 1 needs no old build: the engine it replaced is still
a row (`…: Bytes, engine`), timed in the same run.

- **Brotli quality 1** (p50, one quiet run; fragment = today's `Bytes` row):

  | Input | Bytes (fragment) | Bytes, engine | Google | Bytes ÷ engine | Bytes ÷ Google |
  |---|--:|--:|--:|--:|--:|
  | JSON 1.6 KB | 5.21 µs | 10 µs | 5.96 µs | 0.52 | 0.87 |
  | JSON 119 KB | 95 µs | 175 µs | 152 µs | 0.54 | 0.63 |
  | Main.css 376 KB | 445 µs | 775 µs | 597 µs | 0.57 | 0.75 |
  | dickens 9.7 MB | 38 ms | 51 ms | 45 ms | 0.75 | 0.84 |
  | x-ray 8.1 MB | 16 ms | 21 ms | 27 ms | 0.76 | 0.59 |
  | 64 B, reused encoder | 3.25 µs | (2.83 in `ci-q1-before`) | | +15% | |
  | 64 B, new encoder per stream | 8.46 µs | (8.38 in `ci-q1-before`) | | +1% | |

  Faster than Google's quality 1 at every size measured, and 0.52–0.76 of the engine's time. The 64 B reused-encoder
  cost (+15%) is what its instructions said (+15%).
- **Brotli small-input decode** (`ci-brdec-before` → `quiet-1221`): new decoder per 64 B stream 3.59 → 2.71 µs (−24%),
  reused 2.38 → 1.88 µs (−21%), q11 JSON 1.6 KB 5.34 → 4.29 µs (−20%), q5 JSON 1.6 KB 3.71 → 3.38 µs (−9%). These
  exceed the load's 8–12%. The 119 KB and Main.css rows (−3.1 to −3.5% instructions, today's including later changes)
  read +2.8% to −11%: within what separate runs carry.
- **bzip2 move-to-front** (`ci-bz-before` → `quiet-1221`): x-ray 57 → 39 ms (−32%), mozilla 264 → 199 ms (−25%), samba
  76 → 61 ms (−20%), against dickens 41 → 36 ms (−12%) and xml 11 → 9.9 ms (−10%), whose instructions didn't move.
  Taking dickens as the load's share leaves about −22%, −14%, and −9%, in line with the interleaved harness's cycles
  (−23% x-ray, −15% mozilla). 64 B streams: new decoder 1.83 → 1.71 µs, reused 1.63 → 1.67 µs (unchanged code).
- **lz4 parallel source** (`r3a-after-quiet`, above): 8 MiB 906 µs parallel against 1,611 in order (1.78×), 32 MiB
  3,402 against 6,676 (1.96×), 4 KiB blocks 4,973 against 7,401; 32 MiB parallel 575 syscalls (736 under load).
- **LZBITMAP run copies**: not adopted, so nothing to time.
- **Scheduler**: timed quietly in its own section (`ci-sched-quiet-*`).

## 2026-12-21: #4 second pass, decoders started as units arrive (baselines `r3a-before` → `r3a-after`; M3 Ultra 24P+8E, macOS 27.3, Xcode 27.3's Swift, load 4–11 from other agents: instructions and mallocs; wall times re-checked quietly, `r3a-after-quiet`)

The first pass ("#4 (R3):
designed, not built", below) priced per-stream setup at 20–40 µs. Most of the real per-stream cost was elsewhere:
**decoder tasks that never got a unit**. `make` started `decoders` tasks whenever a stream's unit count wasn't known
up front: `.zst` and `.lz4` read rather than mapped (NativeAEA's `ArchiveFileStage` reads), and every `.bz2`.
NativeAEA asks for `activeProcessorCount` decoders, 32 here, so a 2-frame `.zst` started 30 idle tasks at about 6
mallocs and 8–10 µs of CPU each.

- **What changed:**
  - The producer runs on `run()`'s own task and the emitter is a child, so the task count is unchanged.
  - The producer starts a decoder for each unit it queues, up to the count. This goes through `WorkerStarts.swift`'s
    `StartedJobs`, which has no push of its own, and `WorkerStarts.push(_:to:_:)`, which starts a worker before
    pushing. A bare `jobs.push` doesn't compile.
  - The count started is published once the group has ended (`decodersStarted`, for tests). `decoderCount` is now
    `package`.
  - Nothing is held across streams. The review's 5,760-run stress probe (cancellation, failing reads, trickled input
    and consumers, 2/3/32 decoders) found no hangs, leaks, or wrong results; it is
    `~/Scratch/r3-review.noindex/BytesCompression/Probes/R3Probe/Stress.swift`.
- **Rejected forms:** a cache of stream resources, R3-lite, the full set, and folding `make`'s structures (the table
  below). In short: after this change, reuse could save at most 15–20 mallocs and ≤ 10 µs per stream.

| Form | Why not |
|---|---|
| A cache of stream resources in the library | At most 15 to 20 mallocs and 10 µs a stream once decoders start by the unit. It would keep 50 to 100 MiB resident after one `.bz2` (slots of 4 MiB, workspaces of 7.8 MB), bring decoders back in the middle of a cancelled stream, and make tests' counts depend on what ran before them |
| `StreamResources` handed to `make` (R3-lite) | Saves the same, for a caller that decodes streams one after another: there is none |
| The full set (`withStreamDecoders`) | Its gain was the tasks' mallocs, and most of those are gone |
| `make`'s structures in fewer allocations | 21 to 25 mallocs whatever the count, 1 to 2 µs. Only beside other work on those types |

Mallocs per decode (package-benchmark, 5 iterations). The 8 and 32 MiB rows run at **10 decoders** (as since
2026-12-05), which is why they read about 100–120 where the plan's interposer read 259 at 32. The new small rows run
at every core, as NativeAEA does:

| Row | Before | After |
|---|--:|--:|
| Allocations:Stream_zstd_parallel_1MiB (new, 2 frames) | 236 | **56** |
| Allocations:Stream_lz4_parallel_1MiB (new) | 202 | **52** |
| Allocations:Stream_bzip2_parallel_4MiB (new, 5 blocks) | 205 | **63** |
| Allocations:Stream_bzip2_parallel_8MiB / 32MiB | 97 / 101 | **81** / 100 |
| Allocations:Stream_zstd_parallel_8MiB / 32MiB | 120 / 121 | 118 / 120 |
| Allocations:Stream_xz_parallel_8MiB / 32MiB (count known: the control) | 108 / 112 | 107 / 111 |
| Allocations:Stream_lz4_parallel_8MiB / 32MiB | 101 / 103 | 100 / 102 |

All eleven thresholds were re-taken from `r3a-after`.

Instructions (every core asked for). Wall times come from one run each under load and need a quiet re-check:

| Row (parallel) | Instructions before | after | Wall before → after (µs) |
|---|--:|--:|--:|
| Stream source zstd 1 MiB | 5.75 M | **4.58 M** (−20%) | 247 → 189 |
| Stream source lz4 1 MiB | 4.62 M | **3.87 M** (−16%) | 211 → 193 |
| Stream source zstd 8 MiB | 37 M | 35 M (−5%) | 423 → 368 |
| Stream source lz4 8 MiB | 30 M | 29 M (−3%) | 971 → 909 |
| Stream source bzip2 4 / 8 / 32 MiB | 257 / 503 / 2,041 M | 256 / 501 / 2,038 M | 4,037 → 4,057, 4,502 → 4,760, 7,553 → 7,651 |
| Stream source xz 1 / 8 / 32 MiB | 84 / 636 / 2,592 M | unchanged | 3,830 → 3,521, 4,256 → 4,166, 11,000 → 10,000 |
| Stream source zstd 32 MiB, lz4 32 MiB | 145 M, 120 M | 144 M, 120 M | 994 → 1,046, 3,176 → 3,432 |

- bzip2's wall times moved +0.5 to +5.7% and the 32 MiB zstd/lz4 rows +5–8%. Their instructions didn't move, and
  the review's interleaved probe (3 rounds, `~/Scratch/r3-review.noindex/measure.tsv`) found no change in them. The
  quiet re-check (below) confirms it: interleaved at the rows' 10 decoders, those streams are within 1.5%.
- **Quiet re-check (same day; the machine idle, load under 3, no other agent).**
  - **The probe, interleaved**: the review's `R3Probe-before` and `R3Probe-after` (built before the push-then-start
    and `@inline(__always)` fixes) and a build of the current tree with the review's probe target ("current";
    `~/Scratch/r3-impl-review.noindex/BytesCompression/Probes/R3Probe/`), alternated per stream; fixtures from the
    plan's `gen.sh` (seed 51). Medians over rounds of each run's median:

    | Stream (decoders) | Wall before | after | current | CPU before | after | current |
    |---|--:|--:|--:|--:|--:|--:|
    | zstd 1 MiB (32) | 227 µs | 193 | **186** (−18%) | 590 µs | 358 | **344** (−42%) |
    | lz4 1 MiB (32) | 197 | 183 | **181** (−8%) | 488 | 318 | **313** (−36%) |
    | bzip2 2 MiB (32) | 3,430 | 3,396 | 3,394 (−1%) | 5,988 | 5,526 | 5,514 (−8%) |
    | zstd 8 MiB (32) | 405 | 356 | **358** (−12%) | 3,571 | 2,984 | 2,993 (−16%) |
    | bzip2 8 MiB (32) | 4,759 | 4,750 | 4,747 | 28,288 | 27,981 | 27,900 |
    | zstd 32 MiB (32) | 994 | 988 | 990 | 14,753 | 14,428 | 14,393 |
    | bzip2 32 MiB (32) | 7,607 | 7,588 | 7,593 | 127,261 | 126,828 | 126,551 |
    | xz 8 MiB (32) | 4,180 | 4,176 | 4,160 | 56,787 | 56,706 | 56,492 |
    | bzip2 8 MiB (10) | 4,746 | 4,755 | 4,751 | 28,004 | 27,932 | 27,925 |
    | bzip2 32 MiB (10) | 12,649 | 12,818 | 12,840 (+1.5%) | 111,392 | 111,367 | 111,360 |
    | zstd 8 / 32 MiB (10) | 428 / 1,188 | 428 / 1,183 | 426 / 1,184 | 2,817 / 10,846 | 2,791 / 10,860 | 2,793 / 10,857 |
    | lz4 8 / 32 MiB (10) | 899 / 3,368 | 878 / 3,358 | 884 / 3,356 | 2,608 / 10,515 | 2,590 / 10,541 | 2,587 / 10,530 |

    32 decoders: 7 rounds of 50 decodes; 10 decoders: 5 rounds of 30. The fixes changed nothing measurable (current
    against after: −4% to +1%, CPU −4% to +0.3%). bzip2 32 MiB at 10 decoders is +1.5% in the median, inside its
    rounds' spread (before 12.60–12.83 ms, current 12.75–12.91), with CPU unchanged; every other stream of 8 MiB or
    more is within −1.7% to +0.1% of before.
  - **package-benchmark** (`r3a-after-quiet`, one quiet run; old and new can't be built side by side from one tree, so
    this is a separate run from `r3a-before` and `r3a-after`, both taken under load 4–11): zstd 1 MiB parallel
    247 → 186 µs, lz4 1 MiB 211 → 193, zstd 8 MiB 423 → 355, xz 1 MiB 3,830 → 3,504; bzip2 4 / 8 / 32 MiB 4,037 /
    4,502 / 7,553 → 4,078 / 4,747 / 7,750, zstd 32 MiB 994 → 1,061, lz4 32 MiB 3,176 → 3,402. The quiet run matches
    `r3a-after` within 3% on every parallel row, and the in-order rows (unchanged code) read 5–11% faster quiet than
    in `r3a-before`, so the separate runs carry more than the change; the probe above is the comparison. Instructions
    as `r3a-after`; lz4 32 MiB parallel 575 syscalls (536 in `ci-stream-after`, 736 under load in `-after2`).
- bzip2 under 4 MiB isn't recorded: `make` decodes files under 1 MiB in order.
- **The probe, 32 decoders, interleaved** (the review's `measure.tsv`, medians of 3 rounds):
  - zstd 1 MiB: CPU 724 → 370 µs, wall 244 → 195 µs;
  - lz4 1 MiB: CPU 664 → 347 µs, wall 227 → 199 µs;
  - zstd 8 MiB: CPU 3,661 → 3,068 µs;
  - bzip2 8 and 32 MiB, and xz 8 MiB: within noise.
  The probe's sources are `~/Scratch/r3-plan.noindex/BytesCompression/Probes/R3Probe/main.swift` and
  `~/Scratch/r3-plan.noindex/mcount/mcount.c` (a malloc-counting interposer).
- **`ParallelBlockDecoder`'s streaming paths** (`ParallelBlockDecoder.swift:811`: `.upstream` PBZ in AEA segments,
  `.pbz` from a file it can't describe up front) start `decoders` tasks the same way. Through `unwrap test` on 60
  small `.aea` files (1 MiB each, profile 1; instructions; real times 0.03–0.04 s, below `time`'s resolution):

  | Set | `--decoders 32` | `--decoders 2` |
  |---|--:|--:|
  | PBZ in segments (`-a none` over a pbz `.aar`) | 693–723 M | 652–653 M (6–10% fewer) |
  | Segments compressed | 706–745 M | 695 M (2–7% fewer) |

  This shows, though it's smaller than the `.zst` case (17%).
- **Adopted there too (same day).** A framed stream's producer (`.upstream`, `.pbz` past `describedBlockLimit` or not
  framed to its end, `.slices`) runs on `run()`'s task. It starts a decoder per block it queues through
  `ParallelBlockDecoder.queue(_:to:_:_:)` and `WorkerStarts`.
  - Indexed streams (AEA segments, described `pbz` files) still start `min(decoders, blocks)` up front.
  - `jobs` is a `StartedJobs<BlockJob>`; `ProduceFromFile` also takes the group and the count.
  - `decodersStarted` is published as in `ParallelStreamSource`.
  - `WorkerStarts.swift`'s types became `@usableFromInline` with `@inlinable` members (the decoder's code is
    inlinable; `public import BytesAsync`), plus `StartedJobs.drain(_:)`. `WorkerStarts.started` lost its
    `private(set)`, because inlinable code can't use a narrower setter. `ParallelStreamSource` needed no change.
  - NativeAEA needed no change: it reaches these paths through the public initializers.
  - Review fixes for form A, folded in here:
    - `WorkerStarts.push` now pushes first, then starts a worker. No worker starts after the queue closed, and
      `StartedJobs.init` preconditions `capacity >= workerLimit`. While fewer workers run than the limit, every push
      started one, so a push can't wait. The invariant stays exact, because `unitsProduced` is stored only when the
      producer finishes, after every push succeeded.
    - `push`, `pop`, and `close` are `@inline(__always)`. In the release objects, `ParallelStreamSource.queue` and
      `nextJob` reach `AsyncQueue.push`/`pop` with no `WorkerStarts`/`StartedJobs` frame between. Those calls are
      unspecialized, as at HEAD: `UnitJob` is generic over the stage. `ParallelBlockDecoder` calls
      `specialized AsyncQueue.push`/`pop` for `BlockJob`, as at HEAD.
    - No `codegen-gates.tsv` row: the gates check machine loops, and an async producer's loop is split across
      suspension points, so `Tools/loops` finds none.
    - `StartedJobs.queue` stays internal, not `fileprivate`: the inlinable members read it, so it must be
      `@usableFromInline`.
    - The parallel stream rows' setups precondition that `make` returned a `ParallelStreamSource`.
  - The review's stress probe (`~/Scratch/r3-impl-review.noindex/BytesCompression/Probes/R3Probe/Stress.swift`), run
    against these changes: 4,032 runs, 0 problems.

  Interleaved `Tools/compare-runs`, 5 rounds, 60 files, 32 decoders, before/after binaries built from the same tree
  (instructions are minimums; wall times 0.03–0.05 s, below `time`'s 10 ms resolution; load 7–8):

  | Set | before | after | after, `--decoders 2` |
  |---|--:|--:|--:|
  | PBZ in segments (4 blocks a file) | 912 M | **883 M** (−3.2%) | 879 M |
  | Segments compressed (indexed: unchanged) | 938 M | 938 M | — |

  Cycles were 275 → 253 M for PBZ in segments. After the change, 32 decoders cost what 2 do, give or take 0.5%. This
  set is 1 MiB of Swift source; the 6–10% above came from a different 1 MiB.

  Quiet re-check (same binaries, `~/Scratch/r3-pbd.noindex/bin/`, 5 rounds, idle machine): PBZ in segments 913 M →
  883 M instructions (−3.3%; `--decoders 2` 878 M), cycles 279 → 253 M (−9.3%), peak memory 11.8 → 6.9 MiB; segments
  compressed 938 M both, cycles 315 → 314 M. Wall times 0.03–0.08 s, still below `time`'s 10 ms resolution.
- **Block decoder tests:**
  - `decodesPBZFromAFileAndFromUpstream` now runs at 1, 4, and 32 decoders and checks the counts.
  - New `Tests/BytesCompressionTests/BlockDecoderStartTests.swift`:
    - starts per block at 1–32 decoders over an upstream source (3 blocks), with the segments' indexed count;
    - a `pbz` file cut in block 2's header: 2 started;
    - a producer failing before any block (an unreadable first header, or a failing first segment): 0 started;
    - cancellation while the producer waits on a held segment: 1–2 of 8 started;
    - short after long (a file past the described limit starts 8, then 2).
  - With every decoder started, 5 tests fail: the four starting ones and `decodesPBZFromAFileAndFromUpstream`.
  - Suites:
    - BytesCompression, in full: 747 tests;
    - NativeAEA: 213;
    - NativeArchives: 201;
    - the real tree's block decoder and stream suites: 86.
  - The real tree builds with tests and no warnings; SwiftFormat is clean.
  - `Tools/codegen-gates BytesCompression`: 24 ok. The `Allocations:Stream_*` thresholds pass, with the new setup
    preconditions.
  - NativeAEA's thresholds: `CompressedFile-bz2-8MiB` 451 → 311 and `-32MiB` 479 → 449 mallocs (form A), both
    re-taken.
    - `SDK-aar` is over its threshold (1,255 against 1,229) with HEAD's code as well, so the drift predates this
      change. It is recorded in `../NativeAEA/RESULTS.md`.
- **Checks:**
  - Tests: the stream suites in debug (53 tests) and in release with `BULK_TESTS=1` (56 in 4 suites) pass.
  - The invariant `decodersStarted == min(decoderCount, unitsProduced)` is checked on every drained source, and new
    tests cover the start counts, starts between scan reads, a producer failing before any unit, cancellation while
    the producer is held in a read, and short after long and cancelled
    (`Tests/BytesCompressionTests/ParallelStreamSourceStartTests.swift`). With the old behavior (every decoder
    started, tried once), they fail across the suite: the new tests, `cutStreams`, `damagedStreams`, and
    `blocksPastTheLevelFail` among others.
  - NativeAEA's 213 and NativeArchives' 201 tests pass.
  - `Tools/codegen-gates BytesCompression`: 24 ok.
  - `Tools/calls … 'ParallelStreamSource.*(queue|produce|startDecoder|run)' --callee swift_allocBox`: none. The
    `addTask` closure contexts are `startDecoder`'s 5 `swift_allocObject` sites, one per plan, as the old `run()` had.

## 2026-12-21: BytesCrypto's rows moved to Bytes' `CryptoBenchmarks`

`CompressionBenchmarks`' crypto rows (ciphers and AEADs, TLS records alone, SHA/HMAC/HKDF/PBKDF2, scrypt, X.509, ECC,
RSA; `ECCBenchmarks.swift`, `RSABenchmarks.swift`, `ScryptX509Benchmarks.swift`, `PrimitiveBenchmarks.swift`, and
`PipelineBenchmarks.swift`'s cipher part) and their 15 gates moved to `../Bytes/Benchmarks/CryptoBenchmarks/`, names
unchanged, thresholds renamed `CryptoBenchmarks.…` (record: `../Bytes/Benchmarks/RESULTS.md`, 2026-12-21). Their
numbers until then stay in this package's baselines; the last is `g3-before-move` (117 rows, M3 Ultra, Swift 6.4.4).
What stays here: the pipelines of codecs and TLS records (`Pipeline …`, `Two passes …`) and their two gates
(`Allocations:Pipeline_deflate_TLS_send`, `Allocations:Pipeline_TLS_inflate_receive`), since Bytes can't depend on
BytesCompression. `Benchmarks/portable-subset.txt`'s cipher and hash lines moved with them.

## 2026-12-21: SE-0525 checked loads

`BrotliStream`'s `isTrivial` scan now uses the checked `RawSpan.load(fromByteOffset:as: SIMD16<UInt8>.self)` in place
of `unsafeLoadUnaligned`. In a `swiftc -O` probe, LLVM merged the checked and unchecked functions: the same
instructions, an `ldp q` pair per 32 bytes, with the range checked once before the loop. The span always ends where
the last block type's map ends, and the Brotli tests pass. `WordReads` stays unchecked: there the checked load adds a
`subs`, a `cmp`, two branches and a `brk` to every load, against a single `ldr`, and the match finders' loads can't
hoist it. Neither change was measured on the Brotli benchmark rows.

## 2026-12-20: scheduler: signal after unlock, encoder copy, parking at once (baselines `ci-sched-before` → `ci-sched-after`, `ci-sched-waits` under load 8–28 from other agents; `ci-sched-quiet-1`…`3`, `ci-sched-final` on an idle machine, load 3.9 before the first round, the benchmark itself the only load after; M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4)

`ChunkScheduler` (`ParallelScheduler.swift`), the parallel DEFLATE and Brotli encoders' one-shot forms.

- **Signal after unlock.** A delivery frees one slot, and at most one worker waits for it: `record` (under the lock)
  clears that worker's registration and returns its index, and the semaphore is signalled after the lock, in
  `deliverInOrder`'s new `then` step (System Trace: every `semaphore_signal_trap` now comes from that closure). The
  output-too-small path still wakes every parked worker under the lock (once per failed call, and a list). A
  registration is still signalled exactly once: the worker is in `wait()` until it is, so it can't register again
  meanwhile, and the semaphore keeps a signal that comes before the wait. On the existing `Parallel deflate`,
  `Parallel Brotli`, and Pipeline rows (`ci-sched-before` → `ci-sched-after`) instructions are within 1% everywhere;
  syscalls and context switches fell on the waiting rows (deflate 1 samba 24 lanes sync 300 → 36 syscalls, 63 → 29
  switches; deflate 6 samba 32 lanes 198 → 65; dickens 32 lanes 123 → 54) but v0's count is mostly `sched_yield`,
  which grows with how long waits last, which grows with the load (the `ci-sched-waits` run's v0 made 35 on the
  first row): not attributable to the change. What it changes is where a woken worker first finds the lock: free.
  Its wall effect is below what the rows resolve (the quiet pass's policies all signal after the unlock).
- **Concurrent encoder copy: profiled, declined (decision 13's gate).** Time Profiler on `Parallel waits deflate 1
  samba` (v0, sync): `_platform_memmove` is 16 of 6,441 ms of the workers' time at 24 lanes and 25 of 8,104 ms at 32
  (0.25–0.31%); `deliverReady`'s own frames ~6 ms. Per call that is ~0.15–0.3 ms of copying by one worker at a time
  in a 2.6–3.2 ms call, overlapped with the other lanes compressing, so the delivery role is busy 5–9% of the call,
  never saturated. Only the tail is on the critical path: the last chunks ready together, copied one after another,
  ~24 × 2–3 µs ≈ 50–70 µs (≤ 2% of the call), which concurrent copies would shorten but not remove (one chunk's copy
  stays serial). A probe that skipped the copy entirely (same binary, a fifth policy, removed) ran the same
  instructions (130 M Main.js, 660–677 M samba: the copy's instructions don't register) and its walls were
  meaningless under load 15–28. Below the 5% gate: not built. The quiet pass doesn't point back at it: the 32-lane
  level 1 rows' walls moved by at most 2% across four wait policies, all with the same serial copy.
- **#5 wait policy: park at once (v1), decided (decision 14).** Four policies were built side by side (a `package`
  `ChunkWaitPolicy` on both encoders, read once per call; rows `Parallel waits CODEC SAMPLE: Bytes, N lanes,
  sync|async task group, vK`, each row's setup checking its own policy's stream with zlib or Google's brotli): v0
  `yieldThenPark` (until now: 16 rounds of `deliverReady` + `sched_yield`, then park), v1 `park` (at once), v2
  `hintThenPark` (a spin of at most 10,000 relaxed loads on an atomic copy of `delivered` and of `failed`, on a
  128-byte line of their own, no delivering in the spin, then confirm under the lock and park), v3 `helpThenPark`
  (one `deliverReady`, then confirm and park). Three interleaved rounds on the idle machine (`ci-sched-quiet-1`…`3`),
  medians; syscalls / cpuTotal (ms) / wall p50 (ms), v0 / v1 / v2 / v3:

  | Row | Syscalls | cpuTotal (ms) | wall p50 (ms) |
  |---|---|---|---|
  | Brotli q1 samba 8 lanes, sync | 14 / 14 / 14 / 14 | 81 / 81 / 81 / 81 | 11 / 11 / 11 / 11 |
  | Brotli q1 samba 8 lanes, task group | 18 / 18 / 18 / 18 | 81 / 81 / 81 / 81 | 11 / 11 / 11 / 11 |
  | Brotli q5 samba 8 lanes, sync | 14 / 14 / 14 / 14 | 245 / 245 / 245 / 245 | 32 / 32 / 32 / 32 |
  | Brotli q5 samba 8 lanes, task group | 18 / 18 / 18 / 18 | 245 / 245 / 245 / 245 | 32 / 32 / 32 / 32 |
  | deflate 1 Main.js 8 lanes, sync | 12 / 14 / 14 / 14 | 10 / 10 / 10 / 10 | 1.34 / 1.34 / 1.34 / 1.34 |
  | deflate 1 Main.js 8 lanes, task group | 17 / 17 / 17 / 17 | 10 / 10 / 10 / 10 | 1.35 / 1.35 / 1.35 / 1.35 |
  | deflate 1 samba 8 lanes, sync | 14 / 14 / 14 / 14 | 60 / 60 / 60 / 61 | 7.88 / 7.89 / 7.89 / 7.92 |
  | deflate 1 samba 8 lanes, task group | 18 / 18 / 18 / 18 | 60 / 60 / 61 / 60 | 7.88 / 7.93 / 7.96 / 7.9 |
  | deflate 6 samba 8 lanes, sync | 14 / 16 / 14 / 14 | 156 / 157 / 156 / 157 | 20 / 20 / 20 / 20 |
  | deflate 6 samba 8 lanes, task group | 18 / 18 / 18 / 18 | 157 / 157 / 157 / 157 | 20 / 20 / 20 / 20 |
  | Brotli q1 samba 24 lanes, sync | 35 / 35 / 35 / 35 | 83 / 83 / 83 / 84 | 4.04 / 4.02 / 4.01 / 4.02 |
  | Brotli q1 samba 24 lanes, task group | 52 / 52 / 51 / 50 | 82 / 82 / 82 / 82 | 3.98 / 3.98 / 3.99 / 3.98 |
  | Brotli q5 samba 24 lanes, sync | 36 / 35 / 35 / 34 | 250 / 253 / 250 / 250 | 12 / 12 / 12 / 12 |
  | Brotli q5 samba 24 lanes, task group | 50 / 50 / 50 / 50 | 249 / 249 / 249 / 251 | 12 / 12 / 12 / 12 |
  | deflate 1 Main.js 24 lanes, sync | 36 / 37 / 36 / 36 | 11 / 11 / 11 / 11 | 0.662 / 0.658 / 0.677 / 0.654 |
  | deflate 1 Main.js 24 lanes, task group | 54 / 53 / 53 / 53 | 10 / 10 / 10 / 10 | 0.648 / 0.623 / 0.628 / 0.63 |
  | deflate 1 samba 24 lanes, sync | 42 / 34 / 33 / 38 | 62 / 61 / 61 / 62 | 2.97 / 2.93 / 2.94 / 2.99 |
  | deflate 1 samba 24 lanes, task group | 52 / 52 / 56 / 52 | 60 / 60 / 61 / 60 | 2.94 / 2.94 / 2.99 / 2.94 |
  | deflate 6 samba 24 lanes, sync | 35 / 34 / 35 / 35 | 158 / 158 / 160 / 160 | 7.45 / 7.47 / 7.51 / 7.53 |
  | deflate 6 samba 24 lanes, task group | 50 / 50 / 50 / 50 | 158 / 160 / 158 / 158 | 7.43 / 7.52 / 7.4 / 7.41 |
  | Brotli q1 samba 32 lanes, sync | 88 / 54 / 51 / 49 | 92 / 92 / 93 / 93 | 3.62 / 3.61 / 3.69 / 3.69 |
  | Brotli q1 samba 32 lanes, task group | 123 / 76 / 72 / 76 | 91 / 91 / 91 / 91 | 3.66 / 3.67 / 3.71 / 3.69 |
  | Brotli q5 samba 32 lanes, sync | 193 / 64 / 59 / 62 | 286 / 287 / 288 / 287 | 11 / 11 / 11 / 11 |
  | Brotli q5 samba 32 lanes, task group | 224 / 86 / 90 / 88 | 285 / 285 / 285 / 285 | 11 / 11 / 11 / 11 |
  | deflate 1 Main.js 32 lanes, sync | 40 / 40 / 40 / 40 | 12 / 12 / 12 / 12 | 0.617 / 0.603 / 0.573 / 0.574 |
  | deflate 1 Main.js 32 lanes, task group | 68 / 70 / 68 / 68 | 10 / 9.73 / 9.9 / 10 | 0.672 / 0.665 / 0.667 / 0.68 |
  | deflate 1 samba 32 lanes, sync | 258 / 85 / 80 / 82 | 70 / 70 / 70 / 70 | 2.63 / 2.62 / 2.59 / 2.57 |
  | deflate 1 samba 32 lanes, task group | 483 / 122 / 124 / 123 | 68 / 68 / 68 / 68 | 2.74 / 2.71 / 2.67 / 2.69 |
  | deflate 6 samba 32 lanes, sync | 125 / 47 / 46 / 46 | 181 / 182 / 181 / 181 | 6.65 / 6.56 / 6.53 / 6.51 |
  | deflate 6 samba 32 lanes, task group | 86 / 70 / 68 / 70 | 180 / 180 / 180 / 180 | 6.68 / 6.42 / 6.4 / 6.61 |

  (Rows reported in whole milliseconds by package-benchmark, 11–32 ms, can't show 2%.) Instructions are the same
  for all four on every row. **cpuTotal**: no policy differs beyond one unit of the reported precision on any row
  (the largest, −2.7% v1 on Main.js 32 lanes task group, is 9.73 against 10 ms). **Syscalls**: at 8 and 24 lanes the
  same (workers rarely wait; deflate 1 samba 24 sync 42 → 33–38); at 32 lanes (24P + 8E: an efficiency core's chunk
  holds the others back) v0 makes 1.6–4× the syscalls of v1–v3 (deflate 1 samba 258 → 80–85 sync, 483 → 122–124
  task group; Brotli q5 193 → 59–64, 224 → 86–90; deflate 6 125 → 46–47), and v1–v3 are within a few calls of each
  other (`Tools/syscalls --callers`, under load earlier: v0 21,733 `swtch_pri`, all from `ChunkScheduler.work`; v1
  337, the setup's v0 call). So v0 loses, and v1–v3 tie on the first two measures. **Wall**, v1 against v2 and v3,
  is within 2% on 25 of the 30 rows; beyond it the differences go both ways and are within one round's noise (v0's
  own Main.js 24 lanes sync rounds were 662, 668, 557 µs): v2 and v3 are 5% faster on deflate 1 Main.js 32 lanes
  sync (0.573 against 0.603 ms; v1's rounds 593–608, v3's 573–574), v2 and v3 2.1% slower on Brotli q1 32 lanes
  sync, v2 2.9% slower on Main.js 24 lanes sync, v3 2.9% slower on deflate 6 32 lanes task group. No consistent
  winner, so the simplest: **v1, park at once.** Against v0, v1's wall is within 2% on every row but two, Main.js
  24 lanes task group (−3.9%) and deflate 6 samba 32 lanes task group (−3.8%), both in v1's favour.

  The other three, `ChunkWaitPolicy`, `waitPolicy`, the hints, and the 120 rows are deleted. The worker's wait is
  now: confirm the slot under the lock, register if busy, park, re-check after waking. Of the rows, two stay
  (`Parallel deflate 1 samba: Bytes, 32 lanes, sync`, `Parallel Brotli q5 samba: Bytes, 32 lanes, sync`, with
  syscalls and context switches): the existing rows run level 1 and Brotli only on up to the performance cores,
  where workers rarely wait, so nothing else measures the parking. The final code on them (`ci-sched-final`, one
  run, idle machine) is v1's: deflate 1 674 M instructions, 78 syscalls, 72 context switches, 70 ms CPU, 2.57 ms wall
  (v1's rounds: 674 M, 78–85, 73–76, 70 ms, 2.59–2.66 ms); Brotli q5 3,655 M, 64, 98, 287 ms, 11 ms (v1's: 3,655 M,
  62–64, 100–107, 287–288 ms, 11 ms). The hooks' `nil` checks don't show.

  The review's note on the task-group form, that v1 parks cooperative-pool threads sooner: it changes what a waiting
  worker's thread does, not how many threads the call holds. Every policy keeps the worker's thread for as long as
  its slot is busy (v0 yielding on it, v1 blocked in `wait()`); the call holds `min(lanes, chunks)` of the pool's
  threads from start to end either way, and other tasks on the pool were never going to get those threads during
  the call. A thread blocked on a semaphore in the cooperative pool doesn't make the pool add one, so at 32 lanes on
  32 cores the pool is full until the call returns, the same as before. It can't deadlock (the lowest undelivered
  chunk's worker never waits), and with v1 a parked thread uses no CPU, where v0's spent it yielding. The occupancy
  that would matter is the call's width against other work, which `lanes` already sets.
- **C6 (overlapping the streaming encoder's rounds): measured, needs its own plan.** 22% of the calling thread's
  running time is idle lanes outside `concurrentPerform`, and each 256 KB flush is 4 chunks for 24 lanes. Time
  Profiler (high frequency) on
  `Pipeline parallel deflate 1 (24 lanes, 64 KB chunks) + TLS send Main.js`: the calling thread spent 30.2 ms in
  `pipelineSend`, 23.6 ms of it in `concurrentPerform` (its own lane's chunk 21.1 ms), and 6.6 ms (22%) outside it
  with every lane idle: TLS sealing and the pipeline's second stage 5.6 ms (19%), delivering, checksums, and the
  history copy 1.0 ms (3%). Each 256 KB flush is a round of 4 chunks of 64 KB, so 20 of the 24 lanes have nothing
  in any round; overlapping a round's sealing with the next round's compression could hide up to ~20% of the
  calling thread's running time (Time Profiler samples running threads: its waits at the barrier aren't in the 30.2
  ms, so the share of wall is somewhat lower). Not built (the plan: report, don't build); it changes the streaming
  encoder's delivery (rounds in flight, two windows) and needs its own plan and review.
- Tests: `ParallelSchedulerTests` (new; the policy suite it replaces, `ParallelWaitPolicyTests`, never made a worker
  park, the review found). `ChunkSchedulerHooks`, a `package` struct on both encoders (`schedulerHooks`, read once
  per call; `nil` closures by default, one check per chunk, registration, or wake-up): `willCompress(chunk)`,
  `didRegister(worker)` after a worker registers and releases the lock, before it parks, `willSignal(worker)` after a
  delivery clears a registration, before the signal. `schedulerIsQuiescent` checks between calls that nothing is
  registered (`parked == 0`, every `waitingFor` −1) and that no semaphore keeps a signal (`wait(timeout: .now())`).
  The tests hold chunk 0 in `willCompress` until every other worker has registered (7 of 8 lanes, 11 of 12; 2 MB in
  32 KB chunks is 64 chunks, past the slots), waiting on the hook's own signal, then let it go: delivery in all three
  forms (sync, task group, queue) and Brotli's; output too small with every other worker parked (capacities 12 and
  100 bytes, a third, all but the trailer; Brotli at 100), then a whole stream from the same encoder; the batch
  stopped from the last registration's hook, every parked worker then woken by deliveries; and a jittered run (12
  lanes, 0–200 yields at each hook, between clearing a registration and signalling it too). Each asserts parks ≥
  lanes − 1 and quiescence after every call. Signalling twice in `then` fails all four tests on the quiescence check
  (11 issues); restored. `ParallelSchedulerBulkTests` is the review's stress probe on the hooks (yields, not
  `usleep`; no globals): lanes 2, 3, 5, 8, 13, 16, 24, 32, 40 calls each over random sizes, a slow chunk that moves,
  jitter at every hook, and each call delivering, failing for room, stopped at a random chunk, or a task group, the
  stream and quiescence checked after each. Fast set: the 4 new tests with `ParallelCancellationTests`,
  `ParallelDeflateTests`, `ParallelInflateTests`, `ParallelBrotli*`, `OneShotReuseTests`, `PipelineTests`,
  `GzipMembersTests`, `FormatDetectionTests` pass (60 tests, 5.2 s debug). TSan (debug, `--sanitize=thread`) on
  `ParallelSchedulerTests` and `ParallelCancellationTests`: 9 tests pass, no reports (51 s).

## 2026-12-20: bzip2 move-to-front and Huffman (baselines `ci-bz-before` → `ci-bz-after`; M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4, other agents building: cycles from interleaved A/B runs)

Details in `Benchmarks/RESULTS-bzip2.md` ("2026-12-20"). bzip2's moves past the list's front register take one
fixed shape (`MoveToFront.moveInFixedShape`: 7 or 15 blocks shifted under a mask, by the block's byte count), not
a loop whose exit mispredicted: x-ray 24.0 → 18.6 cycles a byte (−23%; discarded 34% → 18%), mozilla −15%, dickens
and JSON unchanged in cycles and instructions; package-benchmark x-ray −25%, mozilla −17%, samba −12% wall, at
+26%, +13%, +6% instructions. `move` and the StuffIt decoders are unchanged (their rows too). Two-symbol Huffman
entries weren't probed. Zero-malloc thresholds stay 0.

## 2026-12-20: LZBITMAP run copies (built, not adopted) (baselines `ci-lzb-before` → `ci-lzb-try5`; M3 Ultra, Swift 6.4.4, other agents building: instructions only)

Open-work item #10: copy runs of all-copy groups at one period (within and across 16-group blocks) with 16- or 8-byte
moves, instead of only aligned all-copy blocks of 16. `resolveGroups` marked each group that is a copy after a copy at
the same period and flagged blocks holding runs; `emitGroups` copied a run from a group whose next marks were set
(`runEnd`: 16 marks a load), with the period checked on the run's first group only. Every variant passed the fast tests
(crafted runs at every block offset, periods 8–17, ending at the chunk's and the output's end, partial last groups), and
an adversarial review of the first found no defect (one should-fix, below). Every variant ran more instructions than
before, so the decoder is unchanged:

| Bytes, instructions | before | try 1 | try 4 | try 5 (best) | change | Compression |
|---|---:|---:|---:|---:|---:|---:|
| dickens 64 KB × 16 | 3.278 M | 3.510 M | 3.740 M | 3.463 M | +5.6% | 3.439 M |
| mozilla 64 KB × 16 | 2.804 M | 2.993 M | 3.169 M | 2.942 M | +4.9% | 2.086 M |
| samba 64 KB × 16 | 3.334 M | 3.621 M | 3.786 M | 3.508 M | +5.2% | 3.094 M |
| x-ray 64 KB × 16 | 3.684 M | 3.916 M | 4.145 M | 3.867 M | +5.0% | 3.511 M |
| xml 64 KB × 16 | 3.294 M | 3.405 M | 3.669 M | 3.391 M | +2.9% | — |
| mozilla 16 MB | 53 M | 58 M | 60 M | 56 M | +5.7% | 49 M |
| x-ray 8.1 MB | 29 M | 31 M | 32 M | 30 M | +3.4% | 28 M |
| dickens 9.7 MB | 32 M | 34 M | 36 M | 34 M | +6.2% | 33 M |

- Try 1: marks as "copy at the previous group's period" (the previous group needn't be a copy), lane 0 against the
  previous block's last lane (lane picks, meant as one `ext`), run loop on blocks with 2 or more marks, runs from 2
  groups. Text alternating literal and copy groups at one period set marks with no run, and LLVM merged the three
  shifts with the code around them into lane moves: the vector pass went from about 110 to 161 instructions a block.
- Try 2 (the review's fix: a mark needs the previous group to be a copy too; run starts gated on the next mark) and try 3
  (shifts within the block by `tbl`, a constant 0xFF ORed into lane 0) were worse: LLVM took the constant lane as a
  reason to rebuild the marks a lane at a time (~40 `umov`/`mov.b`).
- Try 4 (period kept = the nibble has no period bytes, runs of 4 or more) kept that lane-move code: 165 instructions.
- Try 5: lane 0's previous bitmap from a `tbx` with a 0xFF fallback (no constant lane): 131 instructions a block, the
  run loop only on blocks with 3 marks in a row. Still +3–6%. The vector pass's extra ~20 instructions a block (0.16
  instructions a byte, every byte) costs more than the runs save: an 8-byte group in the plain loop is 15 instructions,
  and the run path's start test, count, and copy come to about the same for runs under 4 groups; long runs are what the
  aligned all-copy blocks already take.

What's left: mozilla's gap to Compression (1.34× its instructions) isn't runs of copies at one period. The next lead is
where Compression's instructions go on mozilla (per-group work on mixed literal/copy groups, or its handling of
literal-only groups), measured with `Tools/counters` against Compression before another decoder change. The variant is
kept in `~/Scratch/codec-improvements.noindex/LZBitmapDecoder-runs-try5.swift` until that scratch is
removed. The tests stay (`runs`, `runEdges`, `periodicRuns`, `capacities`, truncation of runs and period-3 streams, and
`LZBitmapDecoderCorpusTests`: the corpus whole and as 64 KB streams, `.bulk`). Compatibility: the decoder rejects 0x0C
streams' compressed chunks (level 0's variant, `COMPRESSION_LZBITMAP` at 0x700), as before. The encoder probe (two groups
evaluated speculatively) wasn't attempted in the time box.

## 2026-12-20: Brotli quality 1, Google's two-pass fragment encoder (adopted 2026-12-21 for one-shot calls) (baselines `ci-brenc-before` → `ci-brenc-after`; M3 Ultra 24P+8E, Swift 6.4.4, other agents building: instructions and mallocs; times indicative)

`BrotliFragmentEncoder` (`package`) ports Google's quality 1, `BrotliCompressFragmentTwoPass` (brotli v1.2.1,
pinned in `Tools/test-data`'s `c-references`): calls of `1 << windowBits` bytes, 128 KB meta-blocks, a one-entry hash
table per call (4-byte hashes up to 2^15 entries, 6-byte above), the commands and literals saved, then codes built
from their histograms and written; a stored meta-block where the literals look incompressible
(`ShouldCompress`), and the whole call rewritten stored when that's smaller. Google's tree builders
(`BrotliCreateHuffmanTree`, `BrotliBuildAndStoreHuffmanTreeFast`, `BrotliStoreHuffmanTree`) are a second algorithm in
`HuffmanCodeBuilder`, beside `build`. Its one-shot entry, `compressAll(_:windowBits:into:)`, takes windows 18–24 (below 18 Google's
header says 18 while its calls stay smaller). Wired into `BrotliEncoder`'s quality 1 one-shot on 2026-12-21
("Adopted", below).

**Identity**: the same bytes as Google's `BrotliEncoderCompress(quality: 1)` for every size 0–600 of five kinds of
input (text, random, runs, repeats, and a mix), past the window at 18 and 20 bits, short inputs after long ones
(nothing carries but the bit position), the benchmark samples, and (bulk) dickens, xml, x-ray, samba, mozilla,
Main.js, and Main.css at windows 18 and 22. Matching needs Google's quirks: the first table update after a 4-byte match
hashes its first position twice (breaking it fails two kinds), the unstable Shell sort's order for equal counts, and
`ShouldCompress`'s entropy with the fused multiply-subtract that Homebrew's arm64 build compiles. Workspaces are made
on first use (`BrotliFragmentEncoder()` allocates nothing), and `Allocations:Brotli_encode_q1_fragment` (one-shot,
the 122 KB gate content) counts **0 mallocs** after setup's first call (threshold 0). `codegen-gates.tsv` forbids calls in
the match finder (`createCommands4`/`6`: `blr`) and the command writer (`writeCommands`: `bl`, `blr`).

Instructions (engine: today's `BrotliEncoder` at quality 1; Google: libbrotlienc 1.2.1, Homebrew):

| Input | Engine | Fragment | Google | Fragment ÷ engine |
|---|---:|---:|---:|---:|
| JSON 1.6 KB | 150 K | 80 K | 69 K | 0.53 |
| JSON 119 KB | 3.26 M | 2.05 M | 1.97 M | 0.63 |
| Main.css 376 KB | 12.0 M | 5.54 M | 5.51 M | 0.46 |
| Main.js 3.8 MB | 140 M | 67 M | 66 M | 0.48 |
| dickens 9.7 MB | 600 M | 296 M | 292 M | 0.49 |
| xml 5.1 MB | 119 M | 62 M | 60 M | 0.52 |
| x-ray 8.1 MB | 331 M | 192 M | 226 M | 0.58 |
| samba 20.6 MB | 670 M | 360 M | 359 M | 0.54 |

Times (indicative, machine loaded): x-ray 19 ms fragment, 27 ms Google, 22 ms engine; 1.6 KB 5.5 µs fragment, 6.0 µs
Google.

Sizes, window 22 (`COMPRESSION_REPORT=1 swift test -c release --filter BrotliFragmentSizeReport`):

| Input | Engine | Fragment | Change |
|---|---:|---:|---:|
| JSON 1.6 KB | 332 | 394 | +18.67% |
| JSON 119 KB | 16,394 | 16,126 | −1.63% |
| Main.css | 71,110 | 74,045 | +4.13% |
| Main.js | 841,970 | 893,140 | +6.08% |
| dickens | 3,819,337 | 4,042,051 | +5.83% |
| xml | 730,658 | 764,228 | +4.59% |
| x-ray | 6,644,204 | 6,688,645 | +0.67% |
| samba | 5,260,824 | 5,568,490 | +5.85% |

**Why decision 3 adopts nothing**: its rule takes the fragment path only where it is no larger than the engine's
output, and that holds only for the 119 KB JSON. Small inputs lose most (1.6 KB +18.7%: the fragment path writes
full code descriptions where the engine's are cheaper), and text 4–6% (one-entry hashing finds fewer and shorter
matches than the engine's chains).

**Option (A), for the user to decide**: quality 1 through the fragment encoder for windows of 18 bits and up: about 2×
fewer instructions at every size (0.46–0.63 of the engine's), x-ray faster than Google's, the same bytes as Google's
quality 1 (so its output is what other Brotli users get at quality 1), at the cost of text 4–6% larger and small
inputs up to 19% larger.

**The 1.6 KB fixed cost** stays at 80 K instructions, 11 K over Google's; the stage-2 goal was ≤ 70 K. Removing the
`InlineArray(repeating:)` closures (literal initializers), no zeroing of the run-length scratch (now workspace memory,
written before read, as Google's), and unchecked span accesses in `canonicalCodewords` changed nothing measurable
(package-benchmark's counts are in thousands here). The unchecked accesses were reverted: an A/B of the Deflate
encoder rows in one session (the shared functions at HEAD against these) gave +0.0–2.1% instructions, the
level-1 64 B rows 47 → 48 K and 82 → 83 K (one count in package-benchmark's thousands), no gain. A time profile at 1.6 KB (400,000 calls) puts 77% in the second
pass: the command and distance codes 40% (their complex-code writer over 704 depths 21%, of which the run-length
pass 11%; tree building 10%; three canonical-codeword passes 9%) and the literal code 25% (tree building 11%,
codewords 9%); span index checks inlined through `createTree`, `sortNodes`, and `writeRunLengths` add up to about 11%.
Those are the next places to look.

**One tree writer (decision 5, after review; baselines `ci-brenc3-before` → `ci-brenc3-after`)**: the engine's
`storeComplex` now calls `HuffmanCodeBuilder.brotliRunLengths` and `writeBrotliTree`, the fragment encoder's
run-length pass and writer; only the code-length code's builder differs (the engine's length-limited `build`, the
port's `createTree` with ties broken), built by each caller between the two shared steps. The engine's output is
byte-identical: 189 streams (qualities 1–9 over the two JSON samples, text and random at six sizes, and the first
3 MB of Main.css, Main.js, xml, x-ray, dickens, samba, and mozilla) compared before and after, all equal.
Instructions, engine rows: q1 1.6 KB 151 → 152 K (+0.7%, one count), q1 119 KB +0.1%, dickens +0.2%, Main.js q5
−0.2%, every other q1/q5/q9 row and the 64 B `BrotliEncoder` rows +0.0%.

Also after review: `log2` from Musl on static Linux builds; the corpus tests skip visibly
(`.enabled(if:, "no corpus: Tools/corpus fetch")`); one window and a byte at windows 19 and 21 (fast) and 23 and 24
(bulk: 16 MB is 7 s in debug); the remaining out-of-line `InlineArray(repeating:)` closures (`Tools/calls`) replaced by
literals, except the engine's `size`-generic run-length scratch and `build`'s 180 buckets. `log2Table` stays a literal
`static let` array: statically initialized, no `swift_once` (`Tools/calls`).

**Adopted (2026-12-21; baselines `ci-q1-before` → `ci-q1-after`; M3 Ultra, other agents building: instructions and
mallocs)**: the user chose option (A), "as long as it isn't really larger than Google's". `BrotliEncoder.compressAll`
at quality 1 (and 0) with a window of 18 bits or more runs `BrotliFragmentEncoder`, so `Compressor.compressAll` (both
forms) does too: Google's quality 1 bytes. Everything else keeps the engine, by the decisions above: windows 10–17
(decision 1), streams through `compress(_:into:flush:)` and so `ByteTransform` pipelines, HTTPBytes' content coding
and SocketStream (decision 2: a stream is the engine's even when one call carries all of it, so its bytes don't depend
on the output's room), and `ParallelBrotliEncoder` (lanes prime history across chunks). The fragment encoder is a
stored property that allocates on its first input; `reset()` now resets the engine only once a stream's header was
written. `package var allowsFragments` reaches the engine's one-shot for tests, the size report, and the new
`Brotli encode q1 …: Bytes, engine` rows (which replace `…: Bytes, fragment`); `Allocations:Brotli_encode_q1`
(renamed from `…_q1_fragment`) now gates the public one-shot: **0 mallocs**, as are `…_q1_streaming` and `…_q5`.

Instructions, `Brotli encode q1 …: Bytes` (engine → fragment): JSON 1.6 KB 152 → 80 K (−47%), JSON 119 KB 3.26 →
2.05 M (−37%), Main.css 12.0 → 5.54 M (−54%), Main.js 140 → 67 M (−52%), dickens 601 → 296 M (−51%), xml 119 → 61 M
(−49%), x-ray 331 → 192 M (−42%), samba 670 → 359 M (−46%); q5 rows +0.0%. **The 64 B rows got worse**: reused encoder
33 → 38 K (+15%), new encoder per stream 76 → 92 K (+21%: the fragment workspace's buffers, made on first input). At
64 B the fragment encoder builds and writes codes before its whole-call check stores the input.

**No small-input threshold (stage 2)**: a threshold below which one-shot quality 1 keeps the engine was measured and
declined. Instructions per call (`COMPRESSION_REPORT=1 swift test -c release --filter BrotliQualityOneCrossoverReport`:
`proc_pid_rusage`'s retired instructions over 2,000 calls; prefixes of the 200 KB text sample, the 119 KB JSON, and
random bytes; reused encoder / new encoder per call), and the engine's size against Google's:

| Input | Engine, reused | Fragment, reused | Engine, new | Fragment, new | Engine size | Google | Engine vs Google |
|---|---:|---:|---:|---:|---:|---:|---:|
| text 64 B | 58.7 K | 34.5 K | 99.2 K | 80.5 K | 68 | 67 | +1.5% |
| text 128 B | 59.3 K | 41.0 K | 99.6 K | 86.9 K | 132 | 94 | **+40%** |
| text 256 B | 65.9 K | 47.0 K | 106 K | 92.4 K | 260 | 135 | **+93%** |
| text 512 B | 119 K | 57.2 K | 159 K | 102 K | 199 | 210 | −5.2% |
| text 1 KB | 149 K | 72.6 K | 189 K | 118 K | 320 | 348 | −8.1% |
| text 2 KB | 207 K | 101 K | 248 K | 146 K | 578 | 630 | −8.3% |
| text 4 KB | 314 K | 150 K | 354 K | 195 K | 1,039 | 1,160 | −10.4% |
| text 8 KB | 527 K | 246 K | 568 K | 292 K | 1,961 | 2,195 | −10.7% |
| JSON 64 B | 31.4 K | 38.8 K | 71.8 K | 83.9 K | 68 | 68 | 0% |
| JSON 128 B | 59.0 K | 40.9 K | 99.4 K | 86.3 K | 132 | 116 | **+14%** |
| JSON 256 B | 63.0 K | 45.1 K | 103 K | 90.4 K | 260 | 135 | **+93%** |
| JSON 512 B | 105 K | 54.1 K | 145 K | 99.1 K | 160 | 193 | −17% |
| JSON 1 KB – 8 KB | 126–341 K | 67.8–181 K | 167–382 K | 113–227 K | | | −17 to −22% |
| random 64 B – 8 KB | 33.9–179 K | 55.5–247 K | 74.1–220 K | 101–292 K | stored | stored | 0% |

The fragment encoder costs fewer instructions than the engine on text from 64 B and on JSON from 128 B; the engine is
cheaper only on random input (its sampled entropy check stores without building codes) and the 64 B JSON. And the
engine fails the size bar below 512 B: it stores 128–256 B inputs that Google compresses (+14% to +93%), and is 1.5%
larger on the 64 B text. Every threshold above 64 B breaks the bar, and none at or below it saves anything on text, so
one-shot quality 1 takes the fragment encoder at every size. The 64 B rows' regression (the benchmarks' 64 B piece
behaves as the JSON and random rows here) stays. The engine storing 128–256 B text is its own lead: streams at
quality 1 that flush small messages (SocketStream, HTTPBytes) pay it.

Sizes against Google's quality 1 for each call shape (`COMPRESSION_REPORT=1 swift test -c release --filter
BrotliFragmentSizeReport`; window 22 unless named; "Google streamed" is Google's stream API in the same pieces,
`BROTLI_OPERATION_PROCESS` or `FLUSH`; parallel: 24 lanes, 256 KB chunks, against Google's one-shot):

| Input | Google | One-shot (fragment) | Engine one-shot (before) | Streamed 64 KB vs Google streamed | Streamed in one call | Window 16 vs Google 16 | Window 18 flushed per 64 KB vs Google streamed | Parallel |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| dickens 64 B | 68 | 68 (0%) | 68 (0%) | 68 (0%) | 68 (0%) | 68 (0%) | 68 (0%) | 68 (0%) |
| dickens 1 KB | 612 | 612 (0%) | 586 (−4.3%) | 586 (−4.3%) | 586 (−4.3%) | 586 (−4.3%) | 586 (−4.3%) | 586 (−4.3%) |
| JSON 1.6 KB | 394 | 394 (0%) | 332 (−15.7%) | 332 (−15.7%) | 332 (−15.7%) | 331 (−16.0%) | 332 (−15.7%) | 332 (−15.7%) |
| JSON 119 KB | 16,126 | 16,126 (0%) | 16,394 (+1.7%) | 16,394 (**+1.9%**) | 16,394 (**+1.7%**) | 16,240 (+0.9%) | 16,325 (**+1.5%**) | 16,068 (−0.4%) |
| text 200 KB | 44,585 | 44,585 (0%) | 44,144 (−1.0%) | 44,144 (−4.2%) | 44,144 (−1.0%) | 44,113 (−4.3%) | 44,249 (−4.0%) | 44,341 (−0.6%) |
| x-ray | 6,688,645 | 6,688,645 (0%) | 6,644,204 (−0.7%) | 6,645,372 (−1.9%) | 6,645,372 (−0.7%) | 6,758,630 (−0.2%) | 6,681,272 (−1.4%) | 6,682,252 (−0.1%) |
| Main.js | 893,140 | 893,140 (0%) | 841,970 (−5.7%) | 841,970 (−14.4%) | 841,970 (−5.7%) | 891,363 (−9.4%) | 864,283 (−12.1%) | 861,270 (−3.6%) |
| dickens | 4,042,051 | 4,042,051 (0%) | 3,819,337 (−5.5%) | 3,819,341 (−15.0%) | 3,819,341 (−5.5%) | 4,001,778 (−10.9%) | 3,864,927 (−14.0%) | 3,847,229 (−4.8%) |

The engine's paths are smaller than Google's everywhere but the 119 KB JSON, where they are 1.5–1.9% larger (the one
input where the fragment encoder also beat the engine one-shot): over the 1% bar, recorded rather than hidden. Tests
(`BrotliQualityOneTests`): Google's bytes through `BrotliEncoder.compressAll` (new, reused, quality 0) and both
`Compressor.compressAll` forms at windows 18, 22, 24 over five kinds of input at 15 sizes and the samples; windows
10–17 declare their own window and decode; a stream with all its input in the finishing call gives the engine's
one-shot bytes, and pieces decode; one encoder and one `Compressor` alternating one-shots, streams (finished and
not), and qualities 1, 5, 9. Breaking the window gate (17) traps the fragment encoder's precondition in
`smallWindowsKeepTheEngine`.

## 2026-12-20: stream source frames, locks, parallel .lz4 (baselines `ci-stream-before` → `ci-stream-after` → `ci-stream-r10a` → `ci-stream-after2` → `ci-stream-after3`; M3 Ultra 24P+8E, Swift 6.4.4, load 6–42 from other agents: mallocs, syscalls, instructions; times indicative)

Built
in a COW clone with the other agents' in-progress Brotli/bzip2 files at HEAD (the tree didn't build mid-edit).

- **R10a**: `decode(_:)` split into one async function per plan (`decodeXZ`, `decodeLzip`, `decodeZstd`, `decodeBZip2`,
  `decodeLZ4`), each the decoder task's body (a dispatching `decode` kept a frame more: same counts). xz −9/−10 per
  stream (10 decoders: −1 per task), zstd ±1, **bzip2 +10** (+1 per task: its frame past the task allocator's first
  slab, fixed in stage 2 below: 97 / 101).
- **#2 `.lz4` in parallel** (`Plan.lz4`): the producer walks frame and block headers (through the shared header window,
  `readHeader`, or the mapping), each frame's independent blocks queued as runs of up to 512 KiB decoded (and bytes;
  `lz4ClosesUnit`), decoded by `LZ4FrameBlocks.decodeIndependent` (block checksums checked) into slots of run + 16 bytes
  of wild-copy slack. Frames of linked blocks, blocks larger than a run, or a content-checksum flag other than the first
  frame's are one in-order unit each (the emitter's streaming decoder); a legacy frame, a dictionary, or a header that
  doesn't check out sends the rest in order; a bad block header after runs of its frame were queued is a failing unit.
  Content sizes are checked as the frontier passes each run; content XXH32s are hashed by the push token's holder,
  outside the lock, splitting at per-frame decoded-offset boundaries recorded as the frontier passes each frame's
  last run (a frame ending exactly at a block's end, recorded after the block was hashed, is checked under the lock
  when it's recorded or when the token comes back). The descriptor parser is shared with `LZ4FrameDecoder`
  (`LZ4FrameDescriptor`).
- Fixture: `lz4 -B5` (256 KiB independent blocks, content checksum) of the mixed 8/32 MiB content.

| Row | before | after | r10a | after2 (stage 2) | after3 (bzip2 frame) |
|---|---:|---:|---:|---:|---:|
| Allocations:Stream_xz_parallel_8MiB / 32MiB | 116 / 120 | 107 / 109 | 107 / 110 | 107 / 111 | 108 / 112 |
| Allocations:Stream_zstd_parallel_8MiB / 32MiB | 117 / 120 | 118 / 119 | 120 / 120 | 120 / 121 | 120 / 121 |
| Allocations:Stream_bzip2_parallel_8MiB / 32MiB | 106 / 110 | 116 / 120 | 117 / 121 | 117 / 121 | **97 / 101** |
| Allocations:Stream_lz4_parallel_8MiB / 32MiB | — | 97 / 101 | 99 / 101 | 101 / 103 | 101 / 102 |
| Stream source zstd 8 / 32 MiB: parallel, syscalls | 237 / 579 | 239 / 523 | — | 165 / 479 | — |
| Stream source zstd 32 MiB: parallel, instructions | 144 M | 144 M | — | 144 M | — |
| Stream source bzip2 8 / 32 MiB: parallel, instructions | 445 M / 1,807 M | — | — | 445 M / 1,807 M | 445 M / 1,807 M |
| Stream source lz4 8 MiB: parallel / in order, instructions | — | 30 M / 27 M | — | 30 M / 27 M | — |
| Stream source lz4 32 MiB: parallel / in order, instructions | — | 119 M / 111 M | — | 121 M / 111 M | — |
| Stream source lz4 8 MiB: parallel / in order, wall | — | 0.97 / 1.78 ms | — | 0.98 / 1.80 ms | — |
| Stream source lz4 32 MiB: parallel / in order, wall | — | 3.33 / 7.30 ms (2.19×) | — | 3.47 / 7.44 ms | — |
| Stream source lz4 4 KiB blocks 32 MiB: parallel / in order, wall | — | — | — | 5.81 / 8.19 ms | — |
| … instructions, syscalls, context switches (parallel) | — | — | — | 183 M (120 M in order), 5,891, 1,341 | — |

Mallocs vary ±2 between runs (how many of the 10 decoders take a unit). lz4's 32 MiB syscalls rose 536 → 736 under
load 14–42 (stage 2 took a critical section out of lz4's push path and added none); not rechecked on a quiet machine.

The serial XXH32 is the ceiling: 11.5 GB/s here (`XXH32 random (1.0 MB)` 91 µs; dickens 10.6 GB/s), so 32 MiB hashes
in ~3.0 ms and 8 MiB in ~0.76 ms; the parallel rows sit at 90% and 78% of that ceiling. `lz4 -d` is single-threaded
(no like-for-like parallel reference). Thresholds: `Allocations:Stream_lz4_parallel_{8,32}MiB` 99 / 101 (flat), xz
lowered to 107 / 110, bzip2 to 97 / 101 (stage 2). Locks: stage 2 below.

Tests (`ParallelStreamSourceLZ4Tests.swift`, in `ParallelStreamSourceTests`): every option set (`-BX`,
`--no-frame-crc`, `--content-size`, `-B4`–`-B6`, `-BD`) read and mapped at three block sizes, the concatenation (a
skippable frame, an empty frame, five frames in order among runs), stored blocks, `chooses` (BI parallel; BD, legacy,
dictionary, one run in order), wrong content sizes, damaged content and block checksums, a block header past the
largest, a frame ending at a block's end with a bad checksum, 16 cuts, trickled consumer with the fewest buffers,
cancellation mid-stream; bulk: every cut of a stream of small frames. Breaking the hash compare fails
`lz4DamagedFrames`. 66 tests in the four stream-source and LZ4 suites pass.

### Stage 2: review fixes, lock cuts, the malloc breakdown (`ci-stream-after2`, `ci-stream-after3`)

A review of parallel `.lz4` (12 probes, the frame-boundary race among them) found no correctness bugs. Then:

- **Blocks bounded by what they can decode to.** A compressed block of n bytes decodes to at most 255n − 1,001 bytes
  (n ≥ 4; n − 1 below 4). The block's first match needs a literal before it, so the most is one literal and one
  offset-1 match whose length uses every other byte (`LZ4FrameBlocks.maximumDecodedSize(compressedSize:)`). A second
  sequence spends 3 bytes for 19 more, where 3 continuation bytes give 765. A run's bound is now the sum of
  `min(blockMaximum, that)` over its blocks, each also clamped by what a stated content size leaves after the frame's
  stored bytes (`lz4BlockBound`). So a run that overflows its slot can only be a frame that decodes past its stated
  size, which is `.mismatch`, as in order. `lz4WorstCaseBlocks` decodes the worst block of each size (1–7, 100, 1,000
  and 1,031 bytes) to exactly the bound, and decodes a frame of them in parallel. The 255:1 ratio limits the gain:
  blocks group only when they compress below `blockMaximum / 255` (16 KiB in a 4 MiB-block frame, 1 KiB in a 256 KiB
  one). The new row `Stream source lz4 4 KiB blocks 32 MiB` uses `lz4 -B4096`'s blocks under a header saying 4 MiB.
  Its runs are about 8 blocks (32 KiB decoded) rather than one, about 1,000 units. Parallel takes 5.8 ms against
  8.2 ms in order: not slower, but with the hand-off cost of small units (183 M instructions against 120 M).
- **The shape walk** counts units as the producer will, across frames, skipping skippable frames. It counts bytes
  after a frame only when they start a frame or a skippable frame, so one run followed by trailing junk now decodes in
  order (`lz4TrailingBytes`). With mapped input, the decoders are clamped to the units counted when the walk reaches
  the end below the decoder count, as Zstandard does (`lz4MappedRunsCountTheDecoders`).
- **The hash travels with the push token.** `takePushable` returns a `Push` (the block and the hash), so taking the
  token needs no second critical section.
- **Frame checks are bounded.** A frame of no bytes compares its checksum with XXH32 of nothing at once, recording
  nothing, and so does a frame whose end the hash has already reached. Records the hash has passed are dropped once
  they're half the storage. Every 256 frames, the producer looks at the checks pending; past `maximumPendingChecks`
  (65,536 records, 1 MiB), it leaves the rest of the file to be decoded in order. Before this, a file of one-byte
  frames could record 16 bytes per frame for a pool's worth of bytes. Tests: `lz4EmptyBlocksAndFrames` (5,000 empty
  frames) and `lz4ManyTinyFrames` (3,000 one-byte frames under a cap of 16, so one unit decodes in order after the
  cap, with a damaged frame before and after it).
- `checkFrame`'s doc now says what it does in each case (and that nothing changes when it fails).
- **Shapes that decode in order, by design.** A file whose first four bytes aren't an LZ4 frame's magic (one that
  starts with a skippable frame, or a legacy frame) decodes whole in order. A frame whose content-checksum flag
  differs from the first frame's decodes in order (that frame only), because the content hash is per stream.
- On trailing junk after good frames, `StreamBlockSource` names block 0 and hands out nothing. The junk fails in the
  same `nextChunk` call that decoded the frames before it, and a failed step's chunk isn't handed out. This is left
  as it is; the parallel source hands out more of the prefix.

**Locks.** `Tools/syscalls --callers` on `Stream source zstd 32 MiB: parallel` (6 decodes) counts 1,124
`sys_ulock_wait2` calls. By caller: `wait(in:)` 235 (copiers waiting for the copier taking buffers), `AsyncQueue.pop`
221 (the jobs queue), `copyAssigned` 177, `blockBuffer` 166, `publish` 119 and `pushInOrder` 69. One cut: a copier
that took a buffer from the pool now looks its block up again in the critical section that installs the buffer,
where it used to take a second one. The other round trips are the R2 shape. A copy's last write is counted before the
copier can wait, in one critical section with the next unit's lookup. Every full block is pushed before any await,
and each unit is published once. Syscalls fell from 579 to 479 at 32 MiB and from 237 to 165 at 8 MiB, with
instructions unchanged.

**Mallocs per decode** come from `Tools/allocations --history` on `Allocations:Stream_bzip2_parallel_8MiB`: counts
over the run's 7 decodes, divided by 7, taken at 117 per decode before the fix below.

| Where | Per decode |
|---|--:|
| Tasks: 12 (10 decoders, producer, emitter), made in `run()`'s group | 41 |
| Task allocator slabs (1 KiB): 2 per decoder task (its closure, `decodeBZip2`), emitter ~5, producer 2 | ~27 |
| Slot and read memory (`RawStorage`, aligned allocations) | ~10 |
| Structures: the source (its pools, queues, atomics) 14, `Results` 4, `AsyncQueue`s 5, waiter queues 2, index pool 2, shape and fixture 4 | ~31 |
| Other (leftover slots, `withDecoding`, publish) | ~4 |

bzip2's +1 per task after R10a came from `decodeBZip2`'s async frame. At 832 bytes (its async function pointer's
size), it took the task past its first slab, so each decoder task malloc'd slabs for it and its callees. The per-unit
body is now a synchronous `@inline(never)` function (`decodeBZip2Unit`). The frame is 640 bytes, and bzip2 is
**97 / 101** (it was 117 / 121, and 106 / 110 before R10a). The same split for Zstandard took its frame from 1,072 to
1,008 bytes but changed no count, because its `ZstdDecoder` lives across awaits; that split was left out.

Tests: 72 in `ParallelStreamSourceTests`, `LZ4FrameDecoderTests`, `StreamBlockSourceTests` and `LZ4DecoderTests` pass
(debug). `ParallelStreamSourceLZ4BulkTests` passes in release. The reviewer's 5 probe tests pass against this code,
apart from the trailing-junk byte-count check, which expects `StreamBlockSource`'s count, as described above.

A second review of these changes found no blockers, lost wake-ups, races or bound errors; TSan and 435 stress
repetitions were clean. Two follow-ups:

- When a content checksum fails, `pushInOrder` now keeps the push token rather than handing it back before `stop`.
  No other copier then hashes or queues a later block and stops the source naming that block instead. `stop`'s close
  still wakes everyone.
- **Two faults (documented, kept).** Take a frame whose content checksum is wrong and that ends inside a pool block,
  followed by a frame whose first unit fails. Decoding in order reports the checksum (`checksumMismatch`). The
  parallel source reports the later unit's failure (`invalidValue`) whenever the frontier reaches that unit before the
  hash reaches the first frame's end, since the block that frame ends in never fills. It reports the checksum when that
  block fills first: when the frame ends at a block's end, or when the second frame's first runs come before its
  failure. Both sources hand out a prefix of the stream, with the first frame unverified. `lz4TwoFaults` pins both
  errors as they are, and `lz4Agree`'s comment describes the case. 73 tests pass in the four suites.

### #4 (R3): designed, not built

The second pass (2026-12-21, at the top of this file) found the per-stream cost was mostly decoders that never got a
unit, and built that instead: decoders start as units are queued.

The design covers both steps of plan item #4, and its review decided against building them now. The per-decode
malloc counts below come from `Tools/allocations --history` on `Allocations:Stream_bzip2_parallel_8MiB`; the slab row
is after the `decodeBZip2Unit` fix, so the total is about 97.

| Row | Today | R3-lite | Full set |
|---|--:|--:|--:|
| A. Tasks: 12 per stream (10 decoders, producer, emitter) | 41 | 41 | ~2 (`withDecoding`'s) |
| B. Task-allocator slabs (1 KiB) | ~7 | ~7 | 0 |
| C. Slot and read memory | ~10 | 0 | 0 |
| D. Structures: the source with its pools, queues and atomics; `Results`; waiter queues; index pool; shape walk | ~31 | ~16 | 2–3 (the source and the `any StreamingBlockSource` box) |
| E. Other | ~4 | ~4 | ~2 |
| Codecs (made on each decoder's first unit, inside A–C) | 9–10 | 0 | 0 |
| **Total** | **~97** | **~65** | **≤ 6** |

- **R3-lite**: a `StreamResources` object passed to `make` and owned by the caller. It holds the slots, the read
  storage, the block pool, the `Results` arrays, the queues and each format's codecs. It serves one stream at a time
  (an atomic flag; a second user gets private resources and never waits). Between streams its storage is reset, regrown
  when it's too small and never shrunk; codecs are reset with `reset()`. It holds no stage, so any `Stage` can use it.
  Tasks are still made per stream.
- **Full set**: `withStreamDecoders(_:decoders:budget:) { set in … }`, whose workers sit in a throwing discarding group
  for the whole scope and take jobs. It would be prototyped here, shaped to move to BytesAsync, with
  `ParallelBlockDecoder` as its second user. Its key points:
  - **Claiming after cancellation:** cancelling the owner stops the current stream, but workers keep popping and fail
    its queued jobs, as `forEachClaimed` does. `close()` wakes workers parked on the jobs queue.
  - **Generation tags:** every job and result carries the stream's generation, so a stopped stream's late result is
    dropped in `publish` and `takeCopy`.
  - **Quiesce event:** an in-flight count per stream, checked under the results lock, so `run()` returns only once
    every worker has released the stream's slots.
  - **The producer as a job:** the producer runs as the stream's first job, the emitter on `run()`'s task. The jobs
    queue has room for slots + 1, so the producer can't block every worker, and the set needs at least 2 decoders.
  - **One stream at a time**, with `.busy` until the consumer has released every block; stopping a stream leaves the
    set usable.
  - **One set per `Stage` type:** erasing the stage would lose `Stage.Failure`.
  - **Errors:** the body is `throws(E)`, and `source(…)` throws `StreamSetError`.
  - **Rows and tests:** new `Allocations:Stream_*_set_*` rows would hold one set across iterations. The tests would be
    the plan's list.

**Verdict: not built.**
- About 100 mallocs and 12 tasks cost roughly 20–40 µs per stream, under 1% of the milliseconds a parallel stream
  takes. Streams small enough for it to matter already decode in order, with no tasks.
- No caller decodes streams serially: NativeAEA makes one source per file.
- A set that decodes one stream at a time would serialize NativeArchives' and Unwrap's concurrent expansions.
- The new primitive's lifecycle (generations, quiesce, stopping a stream without closing the set) is where hangs come
  from.
- Build R3-lite when a client decodes many streams in a row, measured on that client's rows. Build the full set only
  if such a client also needs per-stream task creation gone.

## 2026-12-20: Brotli small-input decode (baselines `ci-brdec-before` → `ci-brdec-after`; M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4, other agents building: instructions and mallocs only)

Profile first (a probe decoding the 1.6 KB q5 stream in
a loop, `Tools/profile --calltree`): the compressed header 48% (code lengths 24%, `HuffmanTable` building 17%), the
fast loop 33%, the careful loop 15% (the last 48 input bytes of every stream).

| Row | Instructions before | after | Change |
|---|---|---|---|
| Brotli decode q5 JSON (1.6 KB) | 55 K | 50 K | −9.1% |
| Brotli decode q11 JSON (1.6 KB) | 67 K | 62 K | −7.5% |
| … streaming 64 KB, q5 / q11 | 56 K / 68 K | 55 K / 67 K | −1.8% / −1.5% |
| Reused coder, 64 B stream | 25 K | 20 K | −20% |
| New coder per 64 B stream | 43 K | 29 K | −33% (allocations 13 → 3) |
| q5 JSON 119 KB, one-shot / streaming 64 KB | 1.469 M / 1.492 M | 1.449 M / 1.476 M | −1.4% / −1.1% |
| q11 JSON 119 KB, one-shot / streaming | 1.671 M / 1.694 M | 1.645 M / 1.672 M | −1.6% / −1.3% |
| q5 / q11 Main.css, one-shot and streaming | | | −1.6 to −1.7% |
| q5 x-ray, one-shot / streaming | 381 M / 383 M | 370 M / 373 M | −2.9% / −2.6% |
| q11 x-ray, one-shot / streaming | 458 M / 461 M | 448 M / 451 M | −2.2% / −2.2% |
| Main.js, dickens, samba, xml (q5, q11, both forms) | | | −1.6 to −2.4% |
| Pipeline TLS + brotli receive 1.6 KB / 119 KB / Main.js | 57 K / 1.737 M / 80 M | 56 K / 1.716 M / 79 M | −1.8% / −1.2% / −1.2% |
| BZip2 (all rows), StuffIt Arsenic, Cyanide, Iron | | | ±0.0–0.2% |

`Allocations:Brotli_decode*` and `Allocations:StuffItArsenic_decode` stay at 0.

Kept:

- **(e) The fast loop to the end of a final input** (`decodeTailFast`): with `decompressAll`'s input (final, decision
  8), a command start with fewer than 48 input bytes left copies them into a 128-byte region of the decoder's workspace,
  zeros after, and runs the fast loop there. Its result counts only if it stopped within the input; past it the stream
  is truncated (`insufficientData`). If it throws, it wrote nothing back and the careful loop decodes the same commands
  from the real input (the error or truncation found there). The careful loop returns to it at each command start.
  Most of the small rows' gain; streamed input (not known to be final) keeps the careful loop.
- **R10b: one allocation for the stream's tables** (`CodecWorkspace`, zeroed, 31 KB): the command table, the tree
  offsets, context modes, both context maps, the prefix codes' scratch, and the tail. A new decoder allocates 3 times
  (workspace, Huffman arena, streaming window; counted with `Tools/runtime-count --break swift_slowAlloc`), not 13.
- **(b) Inverse move-to-front, shared** (decision 9): bzip2's `BZip2Stream.moveToFront` is now `MoveToFront.move`
  (`MoveToFront.swift`), which bzip2, StuffIt Arsenic, Cyanide, and Iron call unchanged (their rows ±0.0–0.2%), and
  Brotli's `finishContextMap` uses through `MoveToFront.inverse`: the list initialized by 16-byte stores only as far as
  the map's highest value (at least 32 bytes), moves in registers below 16 and 16-byte shifts above. Brotli's scalar
  shift loop was there before.
- **(c) Trivial literal trees** compared 16 map entries at a time (`eor`/`orr`/`umaxv`); single-tree context maps
  cleared with one fill.
- **The tables' addresses stored** (`FastTables`): R10b's first form made the command loops' spans from the
  workspace's base plus constant offsets, and the large rows ran +0.1–0.5% more instructions (x-ray q5 streaming +0.5%,
  JSON 119 KB streaming +0.4%; the offsets rematerialized in the loop: 9 more `mov`s, 13 fewer `ldr`s in its command
  body). Each table's address stored in the stream and loaded once per call, as each `UniqueArray`'s was, brought a
  probe of those rows (minimum of 3 runs) to +0.1% or less. The careful loop's extra return condition (`tailFast`)
  measured nothing separately.
- **C4: unchecked arena loads in the command loop**: `BrotliPrefixCodes.decode(_:arena:limit:tree:)`, the arena's
  address taken once per `decodeCommandsFast` call. The invariant (stated on that function): every tree is a table's
  offset from `read`, built whole inside the arena's used entries; the loop's trees come from slots indexed by block
  types below their counts (`switchBlock` keeps them below; see the next item) and by context map values below the tree counts (read below them;
  inverse move-to-front keeps values at positions below a count below it); slots past the counts aren't read, a zeroed
  slot is offset 0 (the meta-block's first table, always built); a code cut short builds the one-symbol table. Debug
  builds assert the type, map value, and arena bounds at each decode. Every large row −1.1 to −2.9% (above, with the
  rest), past the 1% bar. The corrupt-stream tests (`BrotliDecoderTests`, `BrotliSmallInputTests`: 3,000 fixed-seed
  mutations, every cut) pass under Address Sanitizer (`swift test --sanitize address`) with the asserts on.
- **A hole review found in C4's invariant, fixed**: a category with one block type has no block-type or block-count
  code and one block of 2^24 symbols, but zero-output commands (a 4-byte dictionary word with transform 34, "omit
  first 4") let a meta-block hold more than 2^24 commands (the reviewer's stream: 31.5 MB). `switchBlock` then decoded
  with that category's stale codes (another meta-block's, or offset 0): types outside the count, so the fast loop's
  unchecked decode read a stale tree offset, and a count code past 25 trapped on the count tables. An old flaw (the
  checked loads only trapped), made a memory-safety bug by C4. Google fails such streams (`DecodeBlockTypeAndLength`
  with fewer than 2 types); `switchBlock` now throws `invalidValue` there, in both loops. With two or more types the
  codes are the meta-block's, so types stay below the count (a type code is below the count plus 2). The test reaches
  the end of a single block through a `package` decoder seam that shortens it (`BrotliDecoder(singleTypeBlockLength:)`,
  no change otherwise) on Google's quality 0 and 1 streams (one block type everywhere): without the fix it traps (index
  out of bounds); with it, `invalidValue`, one-shot and streamed. Cost: none seen (baseline `ci-brdec-fix` against
  `ci-brdec-after`: every Brotli decode row 0 to −2.2%, but other agents' finished work landed in the tree between the
  two, so the change isn't this fix's alone; no row rose). The suites and the corrupt-stream tests under Address
  Sanitizer pass again.

Not done (left for after the waves, needing Bytes changes): (a) single-symbol tables and replicate steps by vector
stores: the fills are in Bytes' `HuffmanTable.build` (`_buildReversed` was 11–14% of the 1.6 KB profile); (f):
`Tools/calls` on `run`/`readCompressedHeader` found no retain, outlined copy, or unspecialized closure, and the
profile's inlined `_checkIndex` and `min` frames are in `HuffmanTable` (Bytes). The code-length reader
(`readComplexCodeLengths`, 24% of the 1.6 KB profile with its callees, a refill per symbol) is the next lead in
BrotliStream itself. Crafted streams (complex codes with longest code 1–15, the context map's RLE maximum, 256 block
types) need a Brotli bit-writing test builder: not written. The targets q5 1.6 KB ≤ 45 K, q11 ≤ 50 K, and reused 64 B
< 12 K are not met (50 K, 62 K, 20 K): the rest is the header, the two leads above.

Gates (`codegen-gates.tsv`): `decodeCommandsFast` forbids `blr`; `MoveToFront.inverse` requires `vector128` and `umax`
(the move loop, with `tbl` and `ext`, isn't innermost); `readCompressedHeader` requires `vector128` and `eor`. Tests:
`BrotliSmallInputTests` (simple codes of 1–4 symbols in both 4-symbol shapes, values to 255, every cut throws
`insufficientData`, output room around the fast margin, short after long and trickled a byte at a time, inverse
move-to-front against the definition for every highest value, 2,000 corrupt small streams against Google's decoder;
the corpus at q5/q11 one-shot and streamed 4 KB/64 KB and 20,000 corrupt streams in `BrotliSmallInputBulkTests`,
which pass in release). The Brotli, bzip2, StuffIt, streaming-unit, pipeline, and decompressor suites pass, also under `MallocScribble`.
Removing the tail's overrun check fails `everyCutIsTruncated`.

## 2026-12-16 Bytes API review parts A and B (baselines `partab-b-old` → `partab-new` → `rec6-fixes`; M3 Ultra, Swift 6.4.4, machine in use)

Every decoder row within 0.3% in instructions (`Writeups/Bytes-API-Review-2026-12-15.md`, "Measurements"). The
parallel stream sources (`ParallelStreamSource` on BytesAsync's `AsyncBufferPool` since B), 8 MiB:

| Row | after A | after B | `AsyncBufferPool` a struct | Change |
|---|---|---|---|---|
| bzip2, mallocs | 105 | 108 | 106 | +1 |
| xz, mallocs | 115 | 118 | 116 | +1 |
| zstd, mallocs | 117 | 119 | 117 | 0 |
| zstd, instructions | 36 M | 37 M | 36 M | 0 |

The pool was a class over its storage and index pool (one more object each); as a struct it costs none of its own.
The one malloc left for bzip2 and xz is unexplained (probably `AsyncSegmentBufferPool`'s keyed waiters; not checked
with `Tools/allocations`).

## 2026-12-12 RAR 1.5–4.x: `RAR4Decoder` on one thread against 7-Zip and unrar (M3 Ultra 24P+8E, macOS 27.2.1, Xcode 27.3, under load 8–22)

Whole processes, `Tools/compare-runs --rounds 2` (code4bench one round): a release driver
(`~/Scratch/rar4.noindex/rar29-scratch/rar4t`: the archive mapped, every file through one `RAR4Decoder` into a reused
4 MiB buffer, CRC-32 checked) against `7zz t -mmt1` and `unrar t -mt1` (`TestData/rar-references`). Minimum
instructions, then minimum wall time; times are provisional (other agents building), instructions decide. Our
instructions are with literal pairs for long blocks only and before the lookahead order (both below, with D's
instructions and cycles in its own table); our times are from before both.

| Archive | Ours | 7zz | unrar | Ours, s | 7zz, s | unrar, s |
|---|--:|--:|--:|--:|--:|--:|
| MITgcm (2.9, audio filters) | 5.59 G | 8.68 G | 10.3 G | 0.60 | 0.92 | 1.09 |
| prec_asc | 19.8 G | 26.9 G | 28.9 G | 1.69 | 3.23 | 3.66 |
| howfar (29 K small files) | 16.6 G | 23.8 G | 26.5 G | 1.55 | 2.99 | 3.41 |
| code4bench (6.86 GB) | 39.7 G | 52.6 G | 53.5 G | 4.81 | 8.06 | 10.16 |
| LIAM2Suite | 2.20 G | 3.44 G | 3.68 G | 0.25 | 0.45 | 0.49 |
| stereo.wav | 1.41 G | 2.32 G | 2.68 G | 0.15 | 0.25 | 0.30 |
| surround.wav | 5.70 G | 9.78 G | 11.1 G | 0.60 | 0.99 | 1.21 |
| tmm030a1 (2.0) | 11.1 G | 17.0 G | 20.3 G | 1.16 | 2.22 | 2.52 |
| TMM040C2 (2.0) | 3.82 G | 5.66 G | 7.48 G | 0.34 | 0.74 | 0.82 |

The 2.0 archives started above 7-Zip (33.8 G and 7.51 G): the legacy loop ran its whole top (write-out state, staging,
borders) once per symbol. Now it steps until a border would act (22.7 G), and literals run with the state in locals
(15.3 G); two literals per lookup entry, as 2.9 does, cost 3–10% more there and were dropped. Then matches joined
(`decode20Run`: 2.9's `decodeFast` shape, every symbol with the state in locals, stored back at the exits; no `self`
store in the loop, copies `vector128`): tmm030a1 15.3 G → 11.1 G, TMM040C2 5.50 G → 3.82 G. Benchmarks (p50
instructions): `RAR4 decode RAR 2.0 tmm030a1 64 MB` 238 M → 200 M (literal run) → 155 M (`decode20Run`), its allocation gate still
zero mallocs. The final codec rows (p50 instructions, after the pairs rule and the lookahead order below):

| Row | Instructions |
|---|--:|
| `RAR4 decode MITgcm 100 MB: Bytes` | 1,784 M (1,974 M before the pairs rule, 1,701 M after it) |
| `RAR4 decode MITgcm 100 MB: Bytes + CRC-32` | 1,814 M (2,004 M, 1,731 M) |
| `RAR4 decode RAR 2.0 tmm030a1 64 MB: Bytes` | 155 M |
| `RAR4 decode RAR 2.0 tmm030a1 64 MB: Bytes + CRC-32` | 193 M |

MITgcm's prefix rises 5% in instructions with the lookahead order, which takes cycles off (below); 2.0's loop is
unchanged.

Filters, synthetic 128 KiB blocks (`RAR4 filter audio …`, `RAR4 filter RGB …`; the corpora never run RGB): audio's
predictor errors as two 4-lane `sub`/`abs`/`add` sums, 5,669 K → 4,166 K instructions (`vector128+lane-moves`; MITgcm's
process 6.65 G → 6.52 G); RGB's green pass on 48-byte runs with masked neighbours, 4,145 K → 3,754 K (`vector128`).
Times within the load's noise (both rows ~10% slower in that run, unconfirmed on a quiet machine). RAR5's `zeroFill`
is now two clears (`memset`); no row reaches it. 2.0's audio predictor stays scalar: no corpus runs 2.0 audio blocks
(profiles of both zenodo-rar20 archives show none). Verdicts per loop: `RAR4Decoder+Filters29.swift`'s header.

Literal pairs only for long blocks: 2.9's main table got pairs at every table read, a pass over its 2,048 entries that
small files and short blocks never earn back (MITgcm's profile: `CanonicalCode.build` 6.5%, `addPairs` 4.7%). Now a
table gets them when the last block ran 64 KiB or more, or, for a file's first, when 64 KiB or more of the file is left
(unknown sizes: always). Process instructions (cycles), one run each, under load ~10:

| Archive | Pairs always | Never | 32 KiB | 64 KiB (kept) | 256 KiB |
|---|---|---|---|---|---|
| MITgcm | 6.52 G | 5.60 G (2.02 G) | 5.61 G (2.01 G) | 5.59 G (2.01 G) | 5.59 G (2.02 G) |
| howfar | 17.1 G | 16.5 G (5.57 G) | 16.7 G (5.56 G) | 16.6 G (5.61 G) | — |
| prec_asc | 19.9 G | 20.4 G (6.70 G) | 19.9 G (6.21 G) | 19.8 G (6.27 G) | 19.6 G (6.39 G) |
| LIAM2 | 2.24 G | — | 2.26 G (946 M) | 2.20 G (917 M) | 2.17 G (911 M) |
| surround | 6.04 G | — | 5.96 G (2.20 G) | 5.70 G (2.11 G) | 5.70 G (2.11 G) |
| stereo | 1.52 G | — | — | 1.41 G (552 M) | 1.37 G (532 M) |
| code4bench | 39.7 G | — | — | 39.7 G (14.7 G) | — |

Never pairing costs prec_asc 8% in cycles; 256 KiB saves instructions but not cycles there. `CanonicalCode.build`
(Bytes) already fills with vector stores and sorts by counting; its per-symbol loop is scalar, unrolled 5x. RAR5 takes
the same rule (`RAR5Decoder.pairsMinimum`, 64 KiB), the same driver for RAR5 (`rar5t`, every volume's files), process
instructions (cycles), pairs always → 64 KiB → 256 KiB, one round (VTK three): Braid 243 M → 232 M → 232 M (103 M
cycles throughout); sg2 (7 volumes, 6,714 files) 36.1 G → 36.0 G → 35.3 G (13.3 G, 13.3 G, 13.2 G); VTK 8.93 G both
(3.81 G → 3.66 G cycles, three rounds); zeros 5.18 G → 5.18 G → 5.17 G (1.68 G → 1.72 G → 1.68 G). 64 KiB for both
decoders: no row rises beyond noise.

The next symbol looked up before the refill (variant D, both decoders' `decodeFast`): each symbol ends by looking up
the next main-table entry, then refilling, so the refill's load, `rev`, shift, and OR leave the chain from one lookup
to the next (it was refill → peek → table load → consume, latency-bound: 23% of MITgcm's `decodeFast` samples on the
table load). After a literal or a pair at least 45 bits are valid; after other symbols the lookup reads `bits` past
`bitCount`, which an unchecked refill leaves the stream's (`BitRegister.refill(with:)`'s docs; RAR4 consumes at most
38 bits after its last refill, RAR5 47; debug builds assert the lookahead against a fresh read). Process instructions
(cycles), minimum of 3 interleaved rounds (code4bench one), load 7–14:

| Archive | Before | D | Cycles |
|---|--:|--:|--:|
| MITgcm | 5.59 G (2.01 G) | 5.82 G (1.82 G) | −9.5% |
| prec_asc | 19.8 G (6.21 G) | 19.5 G (5.76 G) | −7.2% |
| howfar | 16.6 G (5.55 G) | 16.4 G (5.16 G) | −7.0% |
| code4bench | 39.7 G (14.5 G) | 38.2 G (12.9 G) | −11% |
| LIAM2Suite | 2.20 G (912 M) | 2.24 G (830 M) | −9% |
| surround.wav | 5.70 G (2.10 G) | 6.06 G (1.84 G) | −12% |
| RAR5 Braid | 231 M (99.6 M) | 250 M (92.5 M) | −7% |
| RAR5 VTK | 8.93 G (3.56 G) | 9.32 G (3.42 G) | −4% |
| RAR5 sg2 | 36.0 G (13.3 G) | 38.4 G (12.3 G) | −7.5% |
| RAR5 zeros | 5.18 G (1.63 G) | 5.18 G (1.62 G) | 0 |

Instructions rise up to 8% where cycles fall: latency, not count, bounds these loops. What lost (RAR4, cycles against
before): A, the lookup moved after the consume but the loop top still refilling, made every match refill twice
(MITgcm −6%, prec_asc +15%); B, one refill per symbol but refill → lookup at the bottom of matches, left matches'
chain as it was and cost a second pair check (MITgcm −7.5%, prec_asc +1.5%, howfar +2%); C, B with one pair check
(MITgcm −7%, prec_asc and howfar flat). Only reading past `bitCount` after matches (D) took the refill off every
symbol's chain. `BitRegister` itself is unchanged: Deflate (its own reader), bzip2, and the rest run the same code. An
adversarial review's differential (8,480 sample runs, 60,000 crafted streams chunked, truncated, and flipped, against
the code before) found no difference.

Machine-code gates (`codegen-gates.tsv`, `Tools/codegen-gates BytesCompression`, 15 rows, all pass): 2.9's
`decodeFast`, 2.0's `decode20Run`, and RAR5's `decodeFast` copy matches with `ldr q`/`str q` and `ldp q`/`stp q`, and
no loop of theirs (or `decodeLegacy`'s, or `decodePPMd`'s) makes an indirect call; E8 scans with `cmeq`, delta with
`tbl`, audio's error sums with `abs`/`add`, RGB's green pass vectorized with no calls, PPMd H's symbol search with
`tbl`/`tbx` gathers. Scalar, and why: Huffman decoding itself (each symbol's length decides where the next starts);
the audio and RGB predictors per sample and pixel (each depends on the last); 2.0's audio predictor (no corpus has a
2.0 audio block); 1.5's adaptive decoding (its ranked lists change after every symbol); Itanium's bundles (41-bit
fields at offsets that vary by template, one 16-byte bundle at a time). `RAR4Decoder+Filters29.swift`'s and
`RAR4Decoder+Audio20.swift`'s headers list theirs.

## 2026-12-12 lzip: `LzipDecoder`, and members in parallel (baseline `lzip-initial`; M3 Ultra 24P+8E, macOS 27.2.1, Xcode 27.3, under load)

`.lzip` (`LzipDecoder`): members of versions 0 and 1 (xz decodes version 0, so this does), each LZMA stream (lc 3,
lp 0, pb 2, an end marker) on the shared `LZMADecoder`, its CRC-32 (Bytes' PMULL fold) and sizes checked; bytes after
the last member that don't start `LZIP` end the data unconsumed, as `xz --format=lzip -d` leaves them. `Decompressor`
shares one `LZMAWindow` among `.lzma`, `.xz`, and `.lzip`.

Chunked, one stream, against raw LZMA of the same encoding (`Chunked lzip -6` vs `Chunked LZMA raw -6`, both new;
instructions, p50):

| Input | lzip | raw LZMA | lzip's cost |
|---|--:|--:|--:|
| dickens 9.7 MB | 648 M | 646 M | +0.3% |
| samba | 1,035 M | 1,030 M | +0.5% |
| x-ray | 1,607 M | 1,604 M | +0.2% |
| dickens 976 KB | 73 M | 73 M | +0.2% |

Times equal within noise (dickens 9.7 MB ~51 ms vs ~50 ms). Both rows' allocation gates hold at zero mallocs
(`Thresholds/CompressionBenchmarks.Allocations:Chunked_lzip_6.p90.json`, `…Chunked_LZMA_raw_6.p90.json`).
`Tools/loops` on `LzipDecoder.step`: `vector128+calls` (the calls: `LZMADecoder`'s and the CRC's update); the CRC's
`_fold` is `vector128` (PMULL).

**In parallel** (`ParallelStreamSource`, `.lzip`): members are found from the end by their trailers' member sizes (one
26-byte read per member), version 1 only, the walk reaching offset 0 through valid headers; each member decodes alone
(`LZMA2Decoder.decodeLzipMember`), its LZMA data ending exactly at its trailer, CRC and sizes checked. A member that
doesn't decode on its own has the rest of the file decoded in order from its start (the review found trailing bytes
forged as a trailer walking to a "member" spanning the last real one: parallel failed where in order succeeded). Unit
rules are xz's: members ≤ 128 MiB, average ≥ 64 KiB.

**Against the reference tools** (`Tools/compare-runs`, 3 rounds, a lightly loaded machine). Input: the Silesia
corpus's 12 files concatenated (212 MB). Commands:
- NativeArchives' `unwrap -d` (release) into a fresh folder.
- `xz -dc --format=lzip` (5.8.5) and `brotli -d` (1.2.1) into a file.

`lzip` isn't installed, so `xz` can't make `.lz`: each member is xz's raw LZMA1 at preset 6 (8 MiB dictionary, end
marker) wrapped in an lzip header and trailer by `NativeArchives/Fixtures/sdk-compressed/lzip-members.pl` (`lzip-members.pl
27262976 < silesia.tar`). The `sdk-compressed` set now carries lzip (one member and 16 MiB members) and Brotli files
made this way. `xz` decodes the result identically. "9 members" is
the input split at 26 MiB, one member each, as plzip makes.

| Command | Wall min | CPU | Instructions | Cycles | Peak memory |
|---|---:|---:|---:|---:|---:|
| `unwrap`, `.lz`, one member (49.2 MB) | 1.170 s | 1.190 s | 14.2 G | 4.64 G | 23.1 MiB |
| `xz -dc`, one member | 1.610 s | 1.600 s | 13.2 G | 6.36 G | 9.9 MiB |
| `unwrap`, `.lz`, 9 members (49.5 MB) | 0.250 s | 1.310 s | 14.4 G | 4.82 G | 289.1 MiB |
| `xz -dc`, 9 members | 1.650 s | 1.630 s | 13.3 G | 6.42 G | 9.9 MiB |
| `unwrap`, `.br` (`brotli -q 9`, 56.4 MB) | 0.330 s | 0.340 s | 4.24 G | 1.36 G | 60.5 MiB |
| `brotli -d` | 0.320 s | 0.310 s | 3.22 G | 1.28 G | 20.7 MiB |

- **One member:** 27% less wall time than xz for 8% more instructions (27% fewer cycles).
- **Nine members:** 6.6× faster, decoded in parallel. The peak is the members in flight, each decoded whole into a
  26 MiB buffer.
- **Brotli:** even with `brotli -d` in wall time, for 32% more instructions; the extra instructions are the CLI's
  output path, a fresh folder, and progress. The decoder alone has its rows ("Brotli decode") above.
- unwrap's footprint includes its output buffers, which xz and brotli don't keep.

## 2026-12-12 StuffIt method 6 and StuffIt X's Darkhorse (M3 Ultra 24P+8E, macOS 27.2.1, Xcode 27.3, under load)

**Method 6** ("Fixed Huffman", StuffIt 1.x), which no other decoder reads (XADMaster 1.10.8 has it commented out),
reverse-engineered by an agent from StuffIt-Go's samples, compressed and stored: `StuffItFixedHuffmanDecoder`. A fork
is blocks of at most 32,767 bytes of PackBits; a block's big-endian Int32 size is negative for a stored block, else a
PackBits length, a count of byte values (1–256) in frequency order, and their codes, the k-th value taking a fixed
canonical code of rank k (3 to 13 bits, the same table whatever the count), then filler to the block's size (stale
buffer contents). A 13-bit lookup, rebuilt per block, decodes each code with one load. The three forks decode to their
CRCs and match the stored copies byte for byte.

**Darkhorse** (StuffIt X compression 2): `StuffItDarkhorseDecoder`, LZSS through XADMaster's carry-less range coder
(12-bit weights), a zeroed ring the size of the window (≥ 2^20; the allocation is capped near the stated size, so a
hostile exponent with a small stream doesn't take 1 GiB). Steps near the staged input's end run on trial with an undo
log of weights (at most 64), so trickled input costs no checkpoint copies. The corpus's only stream is M68k-preprocessed
(the filter is unknown: simple BSR/JSR absolute-to-relative rewrites don't reproduce the CRC), so it's checked by
structure: the exact stated size, and a consistent resource fork (header, map, types). NativeStuffIt refuses
preprocessed streams naming the filter.

| Benchmark | Instructions | Per byte | Time | Mallocs, syscalls |
|---|---:|---:|---:|---:|
| StuffIt 6 Fixed Huffman (StuffIt-Go's 3 forks, 80.8 KB) | 1.40 M | 17.3 | 129 µs | 0 |
| StuffIt X Darkhorse (DictionaryViewer's resource fork, 794 → 923 KB, mostly literals) | 184 M | 200 | 33 ms | 0 |

## 2026-12-12 StuffIt X's Cyanide and Iron (M3 Ultra 24P+8E, macOS 27.2.1, Xcode 27.3, under load)

`StuffItCyanideDecoder` (compression 1: a carry-less range coder with 14 ternary Markov models chosen by 27 contexts,
bit-length plus low-bit symbol models, move-to-front with a head swap, then an inverse BWT) and `StuffItIronDecoder`
(compression 6: a range coder over 4-symbol run tables, plain or ranking move-to-front, a run-count model, then an
inverse BWT or ST4; stored blocks), written by an agent in a clone, sharing `StuffItXStaging`, `InverseBWT`, and
bzip2's move-to-front. Both resume at any symbol: unchecked steps while 512 bytes are staged (a Cyanide step reads at
most 24, an Iron step 183); near the end without `.finish`, trial steps from a checkpoint of the models, restored and
replayed on an overrun. Every distinct corpus stream decodes to its CRC-32 (15 Cyanide, 16.1 MB; 9 Iron, 4.57 MB),
whole and trickled. A review ported XADMaster's Iron to Swift (byte-identical on every stream and on toggled ST4 and
ranking bits) and fuzzed 5,700 mutated streams whole, in pieces, and a byte at a time (and 1,900 under ASan): no trap,
hang, or mismatch. It found unlatched errors and empty blocks that didn't end the stream, both fixed.

| Benchmark | Instructions | Per byte | Time | Mallocs, syscalls |
|---|---:|---:|---:|---:|
| StuffIt X Cyanide (BirdFluWAVE, 6.42 MB) | 2,759 M | 430 | 316 ms | 0 |
| StuffIt X Iron (iGlasses, ST4, 2.58 MB) | 635 M | 246 | 78 ms | 0 |

A last pass (`stuffit-perf-before` → `stuffit-perf-inline`): Darkhorse's `step` as `@inline(always)` (the SIL inliner had
left it a call in the grown loop) takes 184 M to 166 M instructions (−9.8%, time −2.9%); the same hint on Cyanide's
and Iron's steps cost Cyanide 4.5% more instructions and gained Iron nothing, so they keep `@inline(__always)`.
Cyanide's profile is `decodeIndex` 39%, `step` 17%, the models' `bump` 10%: bound by the range coder's division and
its latency, already 3.5× faster than unar, left as it is.

Cyanide's linear cumulative-frequency scan was 31% of its time (a top-down scan took 3,089 M instructions to 2,759 M);
next: its `step` isn't inlined (called from 3 sites), and Iron's `linkST4` (22%) and ST4 walk. A byte at a time costs
~20× per byte (two checkpoint copies a call), linearly.

## 2026-12-12 StuffIt X's Brimstone (PPMd variant G) and Deflate (M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

`StuffItBrimstoneDecoder` (StuffIt X's compression 0, `.stuffIt(.brimstone, decodedSize:)`): PPMd variant G with
Brimstone's allocator, written by an agent in a clone and merged unchanged. It reads its own two parameter bytes
(memory 2^exponent, at most ``Decompressor/maximumDictionarySize``, checked before allocating; order 2–64), keeps its
model's block for any later stream that fits, and decodes a symbol only once its input holds the most a symbol can read
(no rollback point in PPMd), so its last symbols wait for `.finish`. Loops the C trusts to end are bounded and throw
`.invalidValue`. It matches XADMaster's C byte for byte on 354 streams (random ones with exponents 11–16, and real ones
with their memory cut to force restarts), and every sample's Brimstone stream (33 catalogs, 8 unencrypted data streams) decodes to
its CRC-32.

| Benchmark | Instructions | Per byte | Time | Mallocs, syscalls |
|---|---:|---:|---:|---:|
| StuffIt Brimstone (Final Vinyl.app's catalog, 1,741 → 12,771 B, order 16) | 7.51 M | 588 | 374 µs | 0 |

XADMaster's C takes ~2,980 µs on the same stream (a `setjmp` per byte). The per-symbol loop keeps its coder and model
in `self` (~67 stores an iteration): the obvious next step.

StuffIt X's Deflate (compression 3, `.stuffIt(.deflate)`) is `DeflateDecoder(variant: .stuffItX)`: a 6-bit HDIST, the
rest standard; the container reads the window byte (15) before it. The samples' 105 Deflate streams decode to their
CRC-32s.

## 2026-12-12 StuffIt methods 2, 3, 5, 8, 15 (baselines `classic-lzw-before` → `classic-after`, `arsenic-initial` → `arsenic-groups`; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

Every classic and StuffIt 5 method StuffIt wrote but 6 now decodes, behind one ``DecompressionFormat`` case,
`.stuffIt(StuffItCoding, decodedSize:)` (method 13's `.stuffIt13` folded in), whose decoders a `StuffItDecoders`
struct makes on first use and keeps. Written by two agents in clones, merged unchanged:

- `LZWDecoder` headerless for method 2 (`reset(maximumBits: 14, blockMode: true, decodedSize:)`; the decode loop
  untouched: the 12 `.Z` rows' instructions equal to 3 digits).
- `StuffItHuffmanDecoder` (3), `StuffItLZAHDecoder` (5: LHarc's `lh1`, a window of spaces), `StuffItMWDecoder` (8):
  each keeps back a partial code rather than staging input (`maximumUnitByteCount` 2,561, 16, 1) and ends at the
  stated size without `.finish`.
- `StuffItArsenicDecoder` (15): a 26-bit adaptive arithmetic coder with 9 models, MTF (bzip2's `moveToFront`),
  StuffIt's randomization, an inverse BWT (`InverseBWT`, shared with Cyanide and Iron to come), bzip2-style RLE; it
  resumes at any symbol (decoded on copies, committed only once its bits were all staged), checks its CRC-32, and
  limits its block (2^9–2^24 bytes, 5 bytes of memory each) by ``Decompressor/maximumDictionarySize``.

Memory to memory, each decoder reused, the samples' largest forks per method; times taken with other builds running:

| Benchmark | Instructions | Per byte | Time | Mallocs, syscalls |
|---|---:|---:|---:|---:|
| Method 2 Compress (3 forks, 2.07 MB) | 52.0 M | 25 | 4.77 ms | 0 |
| Method 3 Huffman (1 fork, 58.8 KB) | 1.47 M | 25 | 178 µs | 0 |
| Method 5 LZAH (2 forks, 482 KB) | 42.0 M | 87 | 6.90 ms | 0 |
| Method 8 MW (2 forks, 22.0 KB) | 599 K | 27 | 34 µs | 0 |
| Method 15 Arsenic (4 forks, 2.95 MB), linear frequency scan | 612 M | 207 | 59 ms | 0 |
| Method 15 Arsenic, groups of 8 skipped by their sums | 488 M (−20%) | 165 | 59 ms | 0 |

Arsenic's time goes to the arithmetic decoder (52%: two dependent `udiv`s and a data-dependent scan per symbol), the
walk (19%: a dependent load per byte), symbol handling (9%), linking (4%); a branchless scan cost +18% instructions for
no measurable time. LZAH's 87 instructions a byte are a bit-at-a-time walk of its adaptive tree and an update per
symbol, inherent to the format. Every corpus fork decodes to its CRC: 285 method-2, 35 method-3, 7 method-5, 4
method-8, 617 Arsenic (11.54 MB, CRC-32s; all 2^19 blocks), and NativeStuffIt's comparison with unar matches them
byte for byte.

## 2026-12-12 StuffIt method 13: `StuffIt13Decoder` (baselines `stuffit13-ring` → `stuffit13-window`; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The first StuffIt codec, on the shared decoder shape: LZ77 over 64 KiB with three
canonical codes read least significant bit first, decoded with `HuffmanTable.CanonicalCode` (a 10-bit primary lookup,
the window bit-reversed with one `rbit`). The benchmark decodes stuffit-samples' three largest method-13 forks (2.43 MB)
with one decoder, into a 1 MiB buffer; every fork's CRC-16 is checked in setup.

| Window | Instructions | Wall clock | Throughput | Mallocs, syscalls, context switches |
|---|---|---|---|---|
| 128 KiB ring, byte copies through a mask | 34.0 M | 3.35 ms | 726 MB/s | 0, 0, 0 |
| 256 KiB linear, last 64 KiB slid to the start; matches by `LZCopy.match` | 24.0 M (−29%) | 2.68 ms (−20%) | 908 MB/s | 0, 0, 0 |

`Tools/loops`: the match copy is `vector128` (16-byte `ldr`/`str q`); `Tools/calls`: the symbol loop calls only on
throw paths, `LZCopy.repeating` (short-period runs over 16 bytes), and the before-the-stream copy. About 10
instructions per output byte, most in the code lookups. Zero thresholds:
`Thresholds/CompressionBenchmarks.Allocations:StuffIt13_decode.p90.json`.

After the tail mode (streams end without `.finish`), the stated size ending the stream before a slide, and the slack
zeroed after compaction (baseline `stuffit13-tail`): 24.0 M instructions (+0.0%), 2,662 µs (−0.5%, noise), 0 mallocs,
syscalls, and context switches; the loops unchanged (`vector128`). The tail paths are out of line and never run on the
benchmark's whole-input `.finish` calls.

## 2026-12-11 debug test time: `while` loops (baselines `round-after` → `while-loops`; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The fast test set went from 289 s (7,914 s CPU) to 52 s (1,485 s CPU): at `-Onone` a `for … in` over a range calls
the standard library's unspecialized iterator, with a tuple-metadata lookup per element (`LESSONS.md`, "Debug test
time is `for … in` over ranges"). Rewritten as `while`: `DeflateCompressor.rebase`, `skip`, `parseFastest`'s
insertion and `writeSequences`; LZMA's careful match copy; `ZstdHistogram.count` and `countBytes`' words;
`computeCodes`; `splitByChunks`' merge; `BrotliPrefixCodes.read`'s sort; `lastDistanceMatch`; bzip2's
`linkPadded`; `XXHash64.rounds`; Bytes' `ByteGroup.init(integerLiteral:)` (also `@inline(always)`) and `BitField`'s
widths; the test helpers `firstDifference`, `SampleBytes.periodic`, `SplitMix64.bytes`, the RAR5 signature scan.
Release code: the same vector instructions per function, 1–21 instructions moved.

| Row | Instructions round-after | while-loops |
|---|---:|---:|
| Deflate 6 dickens (9.7 MB): Bytes | 1,221 M | 1,192 M (−2.4%) |
| Deflate 9 dickens (9.7 MB): Bytes | 2,099 M | 2,084 M (−0.7%) |
| Brotli encode q1 dickens (9.7 MB): Bytes | 602 M | 600 M (−0.3%) |
| Zstd encode L3 dickens (9.7 MB): Bytes | 346 M | 347 M (+0.3%) |
| Deflate 1, Brotli q5/q9, Zstd L1, LZMA, xz stream, bzip2, XXH64 rows | | equal |

Wall times within the runs' drift (−10% to +4.6%).

## 2026-12-11 malloc round (baselines `a3-before-a1` → `a3-after-a1` under load; round total `sweep-after` → `round-after` on a quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Lessons: `LESSONS.md`, "Mallocs and system calls toward zero".

- **ParallelStreamSource**: an advisory atomic count (changed only under the lock, read relaxed) lets `copyAssigned`
  skip the lock when nothing is assigned; `publish` stores, advances, wakes, and takes the next copy in one critical
  section; a copier's last write is counted in its next critical section and every write is pushed before any await (a
  deferred write carried across an await deadlocks once the pool is down to decoders + 1: `trickledConsumerWithTheFewestBuffers`);
  block waiters are resumed outside the lock, 16 per critical section. Codecs are made after a decoder's first job;
  read buffers come from one `readStorage` (none when the stage maps its input); a mapped stage walks zstd frame headers
  in the mapping and clamps decoders to the frames.
- **ParallelInflate and ChunkScheduler**: a worker's "ready" store moves into its first delivery claim (one lock round
  per piece fewer); gzip's CRC combine splits into a per-length shift (worker) and one multiply (under the lock)
  (`DeflateFormat.shift(forLength:)`, `CRC32Shift`; proposed for Bytes as `CRC32.shift`/`combine(_:_:shift:)`).
- `ChunkedDecompressor(maximumDictionarySize:chunkSize:)` (1 byte to 1 TiB) with both buffers in one allocation; the
  DEFLATE code-length table lives in `tables`; `Decompressor(minimumWindowSize:)` and `LZMAWindow.minimumSize` (Native7z
  passes its largest LZMA folder, capped); `BlockContext` made lazily; the slices `FileBlocks` init dropped `decoders:`
  (uncompressed slices use one reader).
- **Not adopted: R7** (parking or spinning on an atomic in `ChunkScheduler` instead of `sched_yield`): 75–92% fewer
  syscalls on the 24/32-lane encoder rows, no time win under load. Patch and binaries in
  `~/Scratch/malloc-round.noindex/impl-compression/` for an idle-machine decision.
- Tests: `mappedFramesCountTheDecoders`, `trickledConsumerWithTheFewestBuffers`, `chunkSizePerInstance`,
  `minimumWindowSize`, `checksumsCombine` above 2^32; `package` `observer`s on `ParallelBlockDecoder` and
  `ParallelStreamSource` (`BlockDecoderEvent`) replaced the block decoders' tests' delays. 553 tests pass; bulk 88.
- Thresholds re-taken: the six `Allocations:Stream_*` gates 134–146 → 107–120; every other gate stays 0.

| Row | Metric | sweep-after | round-after |
|---|---|---:|---:|
| Allocations:Stream_bzip2_parallel_8MiB / 32MiB | mallocs | 132 / 137 | 105 / 109 |
| Allocations:Stream_xz_parallel_8MiB / 32MiB | mallocs | 143 / 145 | 115 / 117 |
| Allocations:Stream_zstd_parallel_8MiB / 32MiB | mallocs | 140 / 140 | 117 / 117 |
| Stream source zstd 8 MiB: parallel | syscalls | 278 | 228 |
| Stream source zstd 32 MiB: parallel | syscalls | 839 | 363 |
| Parallel deflate 1 samba (20.6 MB): 24 lanes, sync | syscalls | 123 | 47 |
| Parallel deflate 6 dickens (9.7 MB): 32 lanes, sync | syscalls | 88 | 52 |

About 18 of the Stream rows' ~28 came from Bytes' one-allocation `RawStorage` and lazy waiter queues; what's left
(~105–118 per stream) is per-stream decoder setup (tasks, slots, codec state). The parallel rows' syscalls move with
scheduling (±10–40% between runs, both ways). Inflate instructions −0.3 to −3.7%. Times: `round-after` against
`sweep-after` drifted 12–20% on rows this round didn't touch (Apple Compression, libdeflate, liblzma, CryptoKit), so no
time claims from this pair.

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (the decoders' shape, the bit register and Huffman builder below,
BytesCrypto's additions, the parallel sources' adoption of BytesAsync): the full suite (1,095 rows) in a worktree at
26c0059 and in a frozen copy of the working tree, one after the other. Judged by instructions and mallocs only
(Spotlight and another agent's tests were running). The rows that moved more than 1% at the p50, or more than 2
mallocs:

| Row (p50s, `Tools/bench-table`) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| Allocations:Stream_zstd_parallel_8MiB | - | - |  | 131 | 140 |
| Inflate JSON (1.6 KB): libdeflate | 21 K | 20 K | -4.8% | - | - |
| LZ4 raw decode JSON (1.6 KB): Compression | 6,300 | 6,195 | -1.7% | - | - |
| LZRAVEN decode Main.js (3.8 MB): Compression | 63 M | 64 M | +1.6% | - | - |
| New coder per 64 B stream: LZMADecoder (raw, streamed) | 160 K | 90 K | -43.8% | - | - |
| PBKDF2-HMAC-SHA1 x1000, 34 bytes: Bytes | 1.356 M | 1.318 M | -2.8% | - | - |
| RAR5 decode Braid (14.9 MB): Bytes | 208 M | 184 M | -11.5% | - | - |
| RAR5 decode Braid (14.9 MB): Bytes + CRC-32 | 212 M | 187 M | -11.8% | - | - |
| RAR5 decode sg2, 7 volumes: Bytes | 36 G | 35 G | -2.8% | - | - |
| RAR5 decode sg2, 7 volumes: Bytes + CRC-32 | 37 G | 35 G | -5.4% | - | - |
| RAR5 decode solid VTK (1.78 GB): Bytes | 8.425 G | 8.2 G | -2.7% | - | - |
| RAR5 decode solid VTK (1.78 GB): Bytes + CRC-32 | 8.871 G | 8.645 G | -2.5% | - | - |
| RSA public key 2048 parse: Bytes | 4,115 | 4,183 | +1.7% | - | - |
| Reused coder, 64 B stream: DeflateDecoder | 4,279 | 4,347 | +1.6% | - | - |
| Reused coder, 64 B stream: LZBitmapDecoder | 1,753 | 1,820 | +3.8% | - | - |
| Reused coder, 64 B stream: LZMA2Decoder (.xz whole) | 3,195 | 3,298 | +3.2% | - | - |
| Reused coder, 64 B stream: LZVNEncoder | 5,479 | 5,603 | +2.3% | - | - |
| SHA-256 64 B (x16384): CryptoKit | 49 M | 53 M | +8.2% | - | - |
| Zstd decode L19 dickens 4 KB: Bytes | 82 K | 83 K | +1.2% | - | - |
| Zstd decode L3 mozilla 1 KB: libzstd | 14 K | 15 K | +7.1% | - | - |
| Zstd encode L1 body Main.js 1 KB: libzstd | 48 K | 49 K | +2.1% | - | - |
| Zstd encode L3 JSON (1.6 KB): Bytes | 63 K | 64 K | +1.6% | - | - |

The RAR5 gains are the bit register and Huffman builder (below); PBKDF2-HMAC-SHA1 is −2.8% with BytesCrypto's
PBKDF2 changes. None of the rises is the change's:
- The 64-byte "Reused coder" rows and RSA's key parse (1,750–4,200 instructions a call) were run twice more, before
  and after alternated: the ranges overlap (LZMA2 3,268–3,288 before, 3,200–3,268 after; LZBitmap 1,782–1,820 and
  1,752–1,790; RSA 4,114–4,122 and 4,122–4,182; Zstd 2,265 and 2,055–2,235). Separate processes' counts this small
  move by up to 10% (2026-12-10, below).
- `SHA-256 64 B (x16384): CryptoKit` (+7.4% at the minimum, 49.40 → 53.05 M) is CryptoKit's code, its call sites in the
  benchmark unchanged (`Tools/calls`); the after binary read 53.05 and 51.76 M in two processes, the before 49.40 M
  each time, so it follows the process, not the code. The Bytes row beside it is unchanged (6.670 M). For an idle look.
- The other references (libzstd, libdeflate, Compression) aren't this package's code.
- `Allocations:Stream_*_parallel_*`: within their run-to-run spread (129–139 and 139–140 before for zstd 8 MiB,
  140 after; two more rounds each read the same in both trees).

Thresholds: the six `Allocations:Stream_*_parallel_*` rows re-taken from `sweep-after` (bzip2 132 → 134 and 135 → 138,
xz 139 → 143 and 142 → 146, zstd 136 → 140 and 136 → 140, for 8 and 32 MiB; tolerance ±16 unchanged); every zero
gate stays 0 (`Allocations:RAR5_decode_Braid` keeps its zero syscalls and context switches: one of the sweep's five
samples saw a context switch, the load's; the check's run saw none). `thresholds check` passes (run in the frozen
after-tree copy against these files: the working tree's tests were being edited).

## 2026-12-11, M3 Ultra (macOS 27.2.1, Swift 6.4.4): one bit register and one Huffman builder (baselines `bits-before` → `bits-after`)

RAR5's `RARBits` became Bytes' `BitRegister<MostSignificantFirst>`;
bzip2's `BZip2Bits` keeps its input bounds and wraps one. `RARCodeTable` and `BZip2Tables` build through
`HuffmanTable.CanonicalCode` (RAR: `.firstPlace`, unrar's rule; bzip2: `.invalid` past the used symbols, libbzip2's
rejection), which fills the primary lookup by code runs. RAR keeps its pair pass.

Whole decodes in one process (`proc_pid_rusage` instructions, minimum of 3 rounds, before and after alternated twice,
the planner's driver; outputs' CRCs identical):

| Input | Instructions before | after | Change |
|---|---|---|---|
| RAR5 solid VTK (1.78 GB) | 8.4248 G | 8.1996 G | −2.67% |
| RAR5 sg2, 7 volumes | 36.176 G | 34.785 G | −3.85% |
| RAR5 Braid (14.9 MB, small files) | 208.23 M | 183.76 M | −11.8% |
| RAR5 zeros (4.56 GB) | 2.1141 G | 2.1109 G | −0.15% |
| bzip2 -9 dickens / mozilla / samba / x-ray / xml | 638.63 / 3,094.6 / 1,010.9 / 636.48 / 171.71 M | 638.39 / 3,094.2 / 1,010.7 / 636.37 / 171.68 M | −0.04 / −0.01 / −0.02 / −0.02 / −0.02% |
| bzip2 -9 JSON 121,857 B | 3,986,453–3,986,503 | 3,985,773–3,985,848 | −0.02% |
| bzip2 -9 JSON 1,640 B | 90,474–90,500 | 90,438–90,557 | ±0.07% (its spread) |

The benchmarks (`Tools/bench-table . bits-before bits-after`, other agents building: times aren't comparable) agree:
RAR5 Braid −11.5%, sg2 −2.8%, VTK −2.7%, zeros −0.2% in instructions; every bzip2 row 0.0 to −0.2%; mallocs unchanged
(0 for the one-shot decodes, 132/137 for the parallel stream sources). The gain is filling the primary by code runs
(`update(repeating:count:)` per code) instead of by index; Braid's small files make table builds a larger share.

Codegen: `Tools/calls` finds no call into `BitRegister`, `CanonicalCode`, or metadata in `RAR5Decoder.decodeFast` or
`BZip2Stream.decodeSymbols`; `CanonicalCode.build` is out of line, specialized per closure (5 specializations, no
indirect calls). `Tools/loops`: `decodeFast` 549 → 531 instructions (`vector128+calls`), bzip2's `decodeSymbols`
227/181 → 229/177 with the same verdicts. Viewing bzip2's code with the block's alphabet size (a runtime count) put
the init's precondition in the per-long-code path, +0.06–0.17% on every bzip2 row; the constant 258 folds it.

NativeRar, `Verify-solid` and `Verify-7volumes` (p50, before and after built side by side): 8,947 → 8,720 M
instructions (−2.5%) and 37 → 36 G; mallocs 12 → 12 and 6,947 → 6,951 (the parallel row varies by thousands).

## 2026-12-10, M3 Ultra (macOS 27.2.1, Swift 6.4.4): the decoders' shape (baselines `decoder-shape-old` → `decoder-shape-new`)

`ARCHITECTURE.md`, "Decoder shape": `RAR5Decoder` as a `ByteTransform`
(`reset(for: RAR5Parameters, solid:, decodedSize:)`, ends by itself, `maximumDictionarySize`, `releaseMemory()`);
LZMA/xz dictionaries up to 4 GiB by default through `Decompressor(maximumDictionarySize:)`; zip's marker-ended LZMA past
its size is `.mismatch` (`.lzma(_, uncompressedSize:, endsWithMarker:)`); `.lzma2(dictionarySize:sizeHint:)`;
`LZ4FrameDecoder`/`LZWDecoder` conform to `ByteTransform`; `ZstdDecoder`'s conformance moved to `Transforms.swift`
(`@inlinable`). Entry points only: instructions don't move.

| Benchmark | Instructions before | after |
|---|---|---|
| RAR5 decode Braid (Bytes, + CRC-32) | 208 M, 212 M | 208 M, 212 M |
| RAR5 decode sg2, 7 volumes | 36 G, 37 G | 36 G, 37 G |
| RAR5 decode solid VTK | 8.425 G, 8.870 G | 8.426 G, 8.871 G |
| RAR5 decode zeros | 2.114 G, 3.255 G | 2.114 G, 3.255 G |
| Zstd decode L3, streaming 64 KB (dickens, mozilla, samba, x-ray, xml) | 147 M, 499 M, 166 M, 114 M, 30 M | the same |
| Reused coder, 64 B stream: ZstdDecoder / XZDecoder | 2,199 / 4,175 | 2,249 / 4,235 |

The 64-byte rows are within what separate processes vary for counts this small (±10%): the untouched LZFSE decoder's
row moved −8.3% and DEFLATE's +0.8% in the same pair of runs (`zs-old` → `zs-new`, the session's snapshots).
`Allocations:RAR5_decode_Braid`: 0 mallocs, 0 syscalls, 0 context switches; the zstd allocation rows 0 mallocs.

## 2026-12-10, M3 Ultra: RAR5 decoding (baselines `rar5-fast` → `rar5-delta` → `rar5-fixes`)

Apple M3 Ultra (32 cores), macOS 27.2.1, Xcode 27.3, Swift 6.4.4. `RAR5Decoder` (RAR 5 and RAR 7: extended distances,
dictionaries to 64 GiB; solid streams; delta, E8, E8E9, ARM filters), `RARHuffman` (11-bit quick table for main symbols,
distance entries carrying slot base and length bonus), `RARFilters` (delta vectorized for 1–4 channels: NEON prefix sum
with `tbl` lane shifts; `Tools/loops` says vector128 for all 4 loops), BLAKE2sp in BytesCrypto. Write-out follows
unrar's `UnpWriteBuf` schedule exactly. Archives and extraction: `../NativeRar/RESULTS.md` (its "Open items" holds
what the RAR work left); lessons: `../LESSONS.md`, 2026-12-10.

### Against the references (idle machine, `Tools/compare-runs --rounds 3`)

Ours is a driver decoding plus CRC-32; the others are built from source (unrar 7.3.2, 7-Zip 26.06) as `7zz t -mmt1`,
`unrar t -mt1`, `unrar t`. Wall min, instructions, cycles.

| Stream | Ours | 7-Zip `-mmt1` | unrar `-mt1` | unrar multithreaded |
|---|---|---|---|---|
| VTK, solid, 1.78 GB, RAR 7 algorithm | 0.88 s, 9.09 G, 3.55 G | 1.27 s, 9.3 G, 5.15 G | 1.78 s, 15.7 G, 7.21 G | 1.00 s, 17.6 G, 8.71 G |
| sg2, 7 volumes, 2.66 GB | 3.37 s, 37.9 G, 13.5 G | 4.57 s, 36.8 G, 18.3 G | 6.92 s, 62.9 G, 27.8 G | 4.82 s, 69.7 G, 33.6 G |
| Braid, 14.9 MB | 0.02 s, 272 M, 106 M | 0.03 s, 255 M, 129 M | 0.04 s, 432 M, 181 M | |

Fastest in time and cycles everywhere, single-threaded even against unrar's multithreaded decoder; instructions on sg2
are 3% above 7-Zip's. Peak memory for ours (400 MiB, 726 MiB) is the driver holding every input volume, not the decoder.

### Benchmarks (package-benchmark, p50)

Instructions and time; `rar5-fast` is the first working fast loop, `rar5-delta` adds the vector delta filter and
`decodeLong` inlined, `rar5-fixes` is after the review's fixes. Times from the full runs (not interleaved: ±5–10%).

| Benchmark | Metric | rar5-fast | rar5-delta | rar5-fixes | delta → fixes |
|---|---|---:|---:|---:|---:|
| Braid (14.9 MB) | Instructions | 284 M | 232 M | 213 M | −8.2% |
| Braid | Time (µs) | 24,000 | 23,000 | 20,000 | −13.0% |
| sg2, 7 volumes | Instructions | 42 G | 39 G | 37 G | −5.1% |
| sg2 | Time (µs) | 3,253,000 | 3,527,000 | 3,219,000 | −8.7% |
| solid VTK (1.78 GB) | Instructions | 8.397 G | 8.378 G | 8.357 G | −0.3% |
| VTK | Time (µs) | 852,000 | 922,000 | 825,000 | −10.5% |
| zeros (4.56 GB) | Instructions | 2.106 G | 2.107 G | 2.113 G | +0.3% |
| zeros | Time (µs) | 161,000 | 167,000 | 154,000 | −7.8% |

(The "+ CRC-32" rows move the same way, adding 4 M on Braid, 0.44 G on VTK, 1.1 G on zeros.) The review's fixes cost
no instructions (the unrar write schedule, filters across window passes) except the history-saving copy, +2%
instructions on VTK and no cycles.

Instructions on sg2 (driver, no CRC), by step:

| Step | Instructions |
|---|---:|
| Start | 42.7 G |
| Literal-first check | 42.1 G |
| Vector delta | 39.5 G |
| `decodeLong` `@inline(__always)` | 37.9 G |
| After the review fixes | 37.2 G |

`mainBits` = 12 was tried: 44.2 G, reverted. The delta filter covers 1.35 GB of sg2's 2.66 GB output. sg2's symbols:
289 M literals, 150 M matches (6 M at distance < 16), 76 K two-literal pairs, 31,546 table reads.

### Allocations

`Allocations:RAR5_decode_Braid`: 0 mallocs, 0 syscalls, 0 context switches (threshold
`Thresholds/CompressionBenchmarks.Allocations:RAR5_decode_Braid.p90.json`).

### Verification

- `RAR_SAMPLES=… BULK_TESTS=1 swift test -c release --filter RAR5` over every RAR5 sample in TestData: 9.2 GiB in 6.9 s.

  | Outcome | Count |
  |---|---:|
  | ok | 7,312 |
  | corrupt, as unrar finds | 2 |
  | unchecked | 5 |
  | skipped archive | 41 |
  | volume sets | 25 |

- Truncation at every cut (bulk) and a trickle a byte at a time.
- `RAR5CraftedTests`: 14 hand-made streams, each checked against unrar's output size and CRC-32.
- Adversarial review: 13 defects, all fixed and each matched against unrar (write schedule; more than 8,192 filters;
  filters in the window's next pass; copies overwriting history; empty or table-only blocks; negative staging counts
  on truncated input; huge dictionaries; solid dictionaries larger than the window; incomplete Huffman tables; a
  quadratic write-out). A 100-seed fuzz against unrar matched across input and output chunkings. unrar's multithreaded
  decoder differs on one crafted stream: `-mt1` is the oracle.

### Later on 2026-12-10: multithreading one stream, declined; a pair at the write border

Decoding one stream on several threads (helpers Huffman-decode blocks into tokens, the decoder applies them) would gain
~1.3× on VTK for ~55% more CPU, and only on single large files. Single-threaded per stream, NativeRar already beats
unrar's multithreaded `t` on VTK (0.86 s against 1.11 s) and DEF CON flac (0.42 s against 0.62 s). Not built.

What was measured (M3 Ultra, macOS 27.2.1, Swift 6.4.4; probes and the draft in `~/Scratch/rar-mt.noindex`, none of
it in the package). unrar 7.3's `unpack50mt.cpp` finds blocks by their headers' sizes, Huffman-decodes two blocks per
worker into items, then applies them on one thread, fork-join per 4 MiB of input. Every block of every corpus stream
carries its tables, and none exceeds 128 KiB packed:

| Stream | Blocks | Packed/block | Unpacked/block |
|---|---|---|---|
| VTK (one solid stream, 1.78 GB) | 4,648 | 41 KB median | 383 KB |
| DEF CON flac (14 streams of ~27 MB) | 1,767 | 16 KB | 16 KB |
| sg2 (6,714 streams) | 4–5 per stream | 22 KB | 80–100 KB |
| rar7-md6g (zeros, 4.3 GB) | 69 | 2.7 KB | 66 MB |

The decoder split in two by a temporary probe: **A**, each block's symbols decoded into literals and sequences
(parallel per block); **B**, the sequences applied to the window (serial). One core, load ~4:

| Stream | Whole decoder | A | B | Sequences | Literals |
|---|---|---|---|---|---|
| VTK | 0.88–1.0 s | 0.76 s | 0.56–0.6 s | 58.6 M | 17.6 M |
| DEF CON flac, one 29 MB file | — | 0.085 s | 0.003 s | 40 K | 28.9 M |

B is expensive on VTK because its matches reach 1–32 MB back into a 32 MB window (cache misses the fused loop hides
behind Huffman work). Why it was declined after review:

- **The ceiling is ~1.3×, not the first estimate's 1.6–2×**: B's 0.56–0.6 s left out the copy to the caller, the
  per-symbol border logic, filters, and the exactness bookkeeping, against the fused decoder's 0.86 s; and it costs
  ~55% more CPU (A + B = 1.36 s of work for 0.86 s).
- **It applies to few archives**: groups can't cross files (NativeRar starts a solid stream's next file after the
  previous one ends), so only one large compressed file gains; archives of many streams already fill the cores.
- **Already ahead single-threaded per stream** (`Tools/compare-runs`, 3 rounds, warm, load ~4–6):

  | Archive | unrar 7.30 `t -mt1` | unrar 7.30 `t` (all threads) | NativeRar |
  |---|---|---|---|
  | VTK (one 1.78 GB solid stream, CRC-32) | 1.94 s, 15.7 G instructions | 1.11 s, 17.6 G | 0.86 s, 8.9 G (`Verify-solid`) |
  | DEF CON 33 flac (40 entries, BLAKE2sp) | 2.44 s, 36.8 G | 0.62 s, 36.5 G | 0.42 s, 13.6 G (`nunarchive -t`) |

- **Large and risky**: new concurrency and unsafe code (slots, a shared helper thread pool, claiming), and a second
  symbol loop that must match `decodeFast`/`decodeOne` bit for bit, with speculation on block boundaries accepted
  only when proven (unrar's own multithreaded mode decodes crafted streams differently from `-mt1`).

**Lead left: BLAKE2sp is the serial path for one large BLAKE2sp-hashed file** (`rar -htb`). CRC-32 costs 0.025 s for
1.7 GB, BLAKE2sp (Bytes' 4-lane NEON) 1.29 s, more than decoding VTK; unrar hashes the leaves on several threads.
Overlapping the hash with decoding (chunk k hashed while k+1 decodes), or splitting the eight leaves over two threads,
is the multithreading that would pay. No corpus has such a file and none can be made here without `rar`.

The review found a fused-loop bug. `decodeFast` stored a two-literal pair entry whose second literal was at its stop,
which put the border write-out a byte later than unrar's; a byte that matters for solid files and sized files ended
by a filter. Fixed, and covered by `RAR5CraftedTests.pairAtTheWriteBorder`, which fails without the fix. Cost
(package-benchmark, the same run): VTK 8.37 → 8.44 G instructions (+0.8%), Braid 213 → 208 M (−2.3%), times unchanged.

## 2026-12-05, M3 Ultra: a benchmark pass (baselines `m3u-1205-before` → `m3u-1205-after`)

Every build (`-portable`, `-portable-no-c` too); the before tree from a snapshot made before any change; Swift 6.4.4,
libdeflate 1.27, xz 5.8.5, zstd 1.6.0, brotli 1.2.1. Instructions from the full runs (load 4–27); times only from
interleaved runs of before and after at load 3–6 (two to three rounds each). What was deferred: the list at this
section's end; lessons: `LESSONS.md`, 2026-12-05.

What changed here: corrupt Zstandard blocks bounded by the block maximum, impossible content sizes refused, a forged
`.xz` index that trapped the parallel plan refused (`HostileSizeTests`); Brotli streaming's window slides freeing as
much as it copies (it copied the whole window to free 256 KiB); parallel Brotli's priming capped at the chunk; the
parallel encoders' slot wait parks instead of spinning on `sched_yield` (one semaphore per worker; a cancelled call can
no longer leave a chunk taken and undelivered); multi-unit stream decoders copy their own units; parallel inflate's
segments copied concurrently into uninitialized buffers. From Bytes: the copy bounds fix, CRC-32's inlinable wrappers,
`@export(implementation)`, BytesCrypto's changes.

| Benchmark | instructions | time (interleaved) |
|---|---:|---:|
| Parallel Brotli q1 dickens (256 KB), 24 lanes | −20.0% | −20% |
| Parallel Brotli q5 dickens (256 KB), 24 lanes | −15.8% | −16% |
| Parallel Brotli q1 Main.js (3.8 MB), 24 lanes | −12.7% | |
| Parallel Brotli q1 samba (20.6 MB), 24 lanes | −4.4% | −2% |
| Parallel Brotli q5 samba (20.6 MB), 24 lanes | −2.8% | 0% |
| Brotli decode q5 samba (20.6 MB), streaming 64 KB | −11.8% | −14% |
| Brotli decode q5 dickens (9.7 MB), streaming 64 KB | −4.5% | −6% |
| Brotli decode q11 xml, dickens, streaming 64 KB | −5.7 to −6.5% | |
| Stream source zstd 32 MiB, parallel | +2.1% | −21% |
| Parallel inflate samba (20.6 MB), 32 lanes | 0% | −9% |
| Parallel inflate, other rows (24 lanes; dickens, Main.js) | 0% | within ±3% |
| Parallel deflate 1 and 6, every lane count | 0% | within ±1% |
| CRC-32 64 B (×16 K) | −13.0% | −7.5% |
| AES-128-GCM seal 64 B (×16 K) / 1,500 B | −14.3% / −6.2% | |
| ECDSA verify / ECDH P-384 | −17.1% / −14.8% | |
| Brotli decode q5 xml, one-shot | +2.1% | |

- **System calls** (now recorded on the parallel and stream rows): the parallel encoders' 1,600–1,900 per call at 32
  lanes, nearly all `sched_yield` (measured on the code before the slot wait changed), are now 35–60. Context switches
  of parallel deflate at 32 lanes 68–79 → 47–49. The time didn't change: the yields were the cost of waiting, not its
  cause. The slot wait's own review found a lost wake-up and an older hang (`LESSONS.md`, "Parking workers"); after
  the fixes, ~17,000 stress runs with injected delays, and TSan, were clean. The parallel copy-out's review found no
  defect (13 jittered points, four deliberate breaks each caught, segment buffers poisoned with random bytes).
- **The zstd stream source's copies contend**: 823 syscalls on its 32 MiB row in the full run at load 27 (the change's
  author measured 130 before and 143 after at lower load: contention grows with load), nearly all
  `ulock_wait2`/`ulock_wake` on the source's lock from `copyAssigned`, `wrote`, `publish`, and `blockBuffer`
  (`Tools/syscalls --callers`); 50% more involuntary context switches and 10% more CPU time, for −21% wall time (−5% on
  another 64-frame fixture). Fewer lock round trips per unit is the next step there.
- **The one rise**: Brotli's one-shot decode, +0.8–2.1% instructions, is the copy bounds fix's extra compare per copy
  (`BytesWriter.copy(fromDistance:count:allowingOverrun:)`); every guard form measured cost about the same. Inflate's
  fast loop doesn't use that function.
- **Allocation thresholds** all pass. The six `Allocations:Stream_*` rows had been failing on this machine since they
  were made on a 10-core M1 Max: each decoder's state is mallocs, and the benchmark used one decoder per core (~300
  against ~136 here). They now use ten decoders on every Mac and pass unchanged.
- Small rows that looked worse in the full runs (a new LZMA decoder per 64 B stream +48%, zstd L1 encode of 1 KB
  +4.8%) were equal in interleaved runs: the LZMA row swings 74–160 K instructions on either side with its dictionary's
  page faults.

**Deferred by the pass's review, with the reason** (labels are the review's; Bytes' and BytesCrypto's items are in
`Bytes/Benchmarks/RESULTS.md`, 2026-12-05):

- C4: Brotli's fast loop's bounds-checked arena loads: speculative, a few percent.
- C5: `copyShortMatch`'s divisions in inflate: a rare branch; inflate already beats libdeflate.
- C6: ParallelDeflate's streaming rounds barrier: a large change.
- D1-4: CRC-64 with more lanes (~0.3% of xz decode); XXH64's small inputs (checksums off by default).
- D2-2: `.lz4` frames decoded in parallel (~2–2.5× on large files): a new `ParallelStreamSource` case, a feature.
- D2-4: rapidgzip-style parallel decoding of sequential `.gz`, and BGZF members: projects of their own.
- The stream source's lock contention (above: 823 lock syscalls per 32 MiB at load 27): fewer lock round trips per
  unit.
- The parallel encoders could copy chunks concurrently, as parallel inflate now does (one copier through
  `deliverInOrder` today).
- Signalling parked workers after unlocking (a shorter lock hold; parking is rare).

## 2026-11-28, later: allocations and system calls in the parallel sources, ParallelDeflate, and prefixes

A survey (`~/Scratch/compression-alloc-survey.noindex`, its probe package `probes.noindex`: rows `P:*`, run with
`swift package --package-path … benchmark --filter 'P:…'`) ranked eight findings; four are fixed. Before is the
survey's run of the same probes and the gates' thresholds before this work; after is this code, the same machine.

| Row | Before | After |
|---|---|---|
| `Allocations:Stream_zstd_parallel_8MiB` / `32MiB` (gate) | 151 / 159 mallocs | 136 / 136 |
| `Allocations:Stream_xz_parallel_8MiB` / `32MiB` (gate) | 162 / 164 | 139 / 142 |
| `Allocations:Stream_bzip2_parallel_8MiB` / `32MiB` (gate) | 171 / 176 | 132 / 135 |
| `P:StreamFile_zstd_32MiB_d10` (a `pread` stage, as NativeAEA's) | 2,521 syscalls, 149 M instructions, 17 ms CPU | 476, 142 M, 16 ms |
| `P:StreamMemory_zstd_32MiB_d10` (the same from memory) | 131 syscalls, 138 M | 127, 139 M |
| `P:ParallelDeflate_stream_16_flushes`, 16 KiB flushes (`AllocProbe pstream 20 16384`) | 5 mallocs a flush in `compressWindow` | 0 |
| NativeAEA `decodedPrefix(512)`, 64 KB streams (`P:aeaPrefix512_*` less `P:aeaOpen_*`; before: `P:prefix512_*`, the old code's replica) | xz 6 mallocs (5 large, 2.9 MB), gzip 7, zstd 7, bzip2 5, LZFSE 5 | xz 4 (3), gzip 5 (3), zstd 5 (4), bzip2 3 (2), LZFSE 4 (3) |

- **Slots carved from one storage** (`ParallelStreamSource`: `slotStorage`, `slotBase(_:)`): a `RawStorage` per slot
  was 2 mallocs each (12 slots at 10 decoders).
- **bzip2's in-order machinery made lazily**: `BZip2Chain`'s input, block, check, and decoder (8 mallocs and 3.4 MB,
  plus an 8 MB workspace) live in a class made the first time a block decodes in order (a regular file has none), and
  each decoder task's 64 KiB `check` buffer the first time a block's runs overflow its slot.
- **The zstd frame walk reads through a window** (`produceFrames`): a stage read per 3-byte block header was a `pread`
  each through a file. A fixed 4 KiB window left 1,350 calls (this fixture's blocks are 4.5 KB: Bytes' encoder at
  level 3), 16 KiB 669, 64 KiB 407; CPU and wall time equal for all three (16 ms, 2.3 ms). A fixed 64 KiB window would
  copy half of a file of libzstd's 128 KiB blocks to read their headers, so a refill reads 64 KiB only after a block
  under 8 KiB and 4 KiB otherwise (one read per header past large blocks, as the 4 KiB window did): 476 calls here.
  The rest of the gap to memory is the decoders' unit reads, inherent to a `pread` stage.
  `ParallelStreamSourceTests.zstdHeaderWindow` sweeps tiny-block frames over 48 shifts so headers end every read at
  every offset; claiming 2 bytes more than a read filled fails it (a precondition), where the unshifted stream alone
  passed.
- **ParallelDeflate's one-chunk round runs on the calling thread**: `concurrentPerform` cost a closure box, two block
  copies, and libdispatch's continuations (5 mallocs) and about 3 system calls a round. A 64 KiB flush on 10 lanes is
  still two 32 KiB chunks in parallel (`job(byteCount:)` splits to 32 KiB to use the lanes), so the probe's 64 KiB
  flushes keep 80 mallocs; flushes up to 32 KiB (SocketStream's messages mostly) allocate nothing. The rest would need
  `dispatch_apply_f`, unavailable in Swift: a C shim and an unsafe context pointer for about 3 mallocs a round
  (Open-Items 39).
- **NativeAEA's `CompressedFile.decodedPrefix(_:)`** made a `ChunkedDecompressor` (two 1.31 MB buffers and 256 KiB of
  staging) and decoded a whole chunk (up to 1 MiB) for 512 bytes. Streaming formats now decode into the prefix through
  a `Decompressor` and a read buffer of a unit's size (at least 64 KiB); the others keep the chunked path. Two things
  the first version got wrong, both caught by the new checks in `CompressedFileTests`: `.Z` reports `.finished`
  wherever its input runs out (the end rule is `DecompressionFormat.endIsFinal(unconsumed:inputEnded:)`, now public),
  and a cut stream must fail as the chunked path did (a one-block LZ4 frame cut short has no decodable prefix), not
  return fewer bytes. Instructions are equal on these 64 KB streams (the old chunk was the whole stream: xz 5,059 →
  5,050 K, gzip 549 → 551 K); on a longer stream the new path stops at the prefix where the old one decoded up to
  1 MiB. What's left: the decoder's state, the read buffer, and the prefix.

Not done (findings 5, 6, 8): task frames overflowing their first slab (1–2 a task), the shape analysis' small arrays
(about 8 an xz stream), and making codecs (Brotli's decoder 13 mallocs; clients reuse theirs). Open-Items 40.

## 2026-11-28: one block-header layout for zstd, one footer check for xz (baseline `consolidate-zstd`)

The record macros stay out of BytesCompression: swift-syntax builds from source here. `ZstdBlockHeader` holds the layout the two decoders, the frame walker, and the encoder share;
`XZStreamFooter` the checks `checkFooter`, the block finder, and the size estimate share. The small zstd decode rows
(L3 at 1–64 KB, L19 at 4 KB) are equal or lower than `step6-zstd-window-new` (a flat 1–2 K: noise under 100 K, not one
block header).

## 2026-11-27: multi-unit streams decoded in parallel (`ParallelStreamSource`; times provisional: load 25–474)

Step 6 of the archive layer's work (`../NativeArchives/RESULTS.md`, "Step 6's timings"). `ParallelStreamSource.make`
(BytesCompressionAsync) returns a parallel source when a stream has independent units, `StreamBlockSource` otherwise,
with the same output contract (blocks in order, full but the last, carry region, `consumedInput`, failures as
`.stream`): xz blocks located from the indexes read from the end (each block's header, padding, and CRC-32/CRC-64
checked against its record); Zstandard frames by walking frame and block headers; bzip2 blocks by a vectorized scan
for the 48-bit magic at every bit offset, a match accepted only where the previous block ended (false matches decoded
and dropped, their waste budgeted to a quarter of the file), each block's CRC checked before any of it is handed out.
Anything irregular decodes in order. NativeAEA's `CompressedFile` and `StreamArchive` use it.

| Benchmark (p50) | Instructions in order → parallel | Wall in order → parallel |
|---|---|---|
| Stream source xz 8 / 32 MiB | 637 → 636 M / 2,596 → 2,594 M | 72 → 23 ms / 304 → 68 ms |
| Stream source zstd 8 / 32 MiB | 35 → 34 M / 142 → 139 M | 3.3 → 1.1 ms / 14 → 5.2 ms |
| Stream source bzip2 8 / 32 MiB | 434 → 459 M / 1,766 → 1,864 M | 68 → 26 ms / 282 → 87 ms |

End to end on `~/Scratch/archives-measure.noindex/single` (instructions and cycles from `/usr/bin/time -l`):

| Input | Ours, parallel | Ours, in order | The tool |
|---|---|---|---|
| `big.bin.xz` (85 blocks) | 10.67 G instructions, 4.16 G cycles | 10.76 G, 4.01 G | `xz -dc -T0`: 16.3 G, 8.96 G |
| `big.bin.bz2` (one stream) | 114.9 G, 50.9 G cycles | 111.6 G, 49.1 G | `bzip2`/`pbzip2`: one core, about 30 s |
| pbzip2-made `big.bin.bz2` | 114.7 G, 51.4 G cycles | — | `pbzip2 -dc -p10`: 226 G, 111 G |
| pzstd-made `big.bin.zst` (127 frames) | 9.52 G, 3.07 G cycles | 9.06 G | `zstd -dc`: 9.88 G; `pzstd -d`: 9.86 G |

Mallocs per decode don't grow with the stream (8 → 32 MiB: xz 162 → 164, zstd 151 → 159, bzip2 171 → 176;
thresholds in `Thresholds/`). The idle wall times are in the plan's step-6 table. Not done: BGZF gzip, xz's SHA-256
check (on either path: BytesCompression doesn't depend on BytesCrypto).

### Review fixes (baselines `step6-zstd-window-old` → `step6-zstd-window-new`)

`ZstdDecoder.decompressAll` (the parallel source's frames) now bounds matches by each frame's window (and the format's
size hint), as streaming does: its history's start moves to the window before each compressed block, nothing per
sequence. Every one-shot row (`Zstd decode L1/L3/L19 …: Bytes`, Silesia and 1–64 KB) has the same instructions at the
table's precision (dickens L3 136 M, mozilla L3 477 M, x-ray L19 164 M; the largest change, dickens L19 4 KB, 82 → 83 K).
Also: an LZ4 `-BD` frame's blocks no longer reach into the previous frame; a block deferred for an emptier buffer is
placed by the next call (a caller keeping more history than 64 KiB waited forever); Zstandard frames too large for a
slot share one streaming decoder; bzip2's waste budget counts a retried false match's extended read. Stream mallocs:
zstd 159–163 at 8 MiB and 159–160 at 32 MiB (thresholds 151 and 159; xz, untouched, 163 against 162: the decoders that
take a unit, and so make their read buffers, vary with scheduling). The six `Allocations:Stream_*` rows now carry a
tolerance of 16 (`StreamSourceFixtures.allocations`): within it, all pass; something per unit would grow 4x from 8 to
32 MiB.

Idle, through `nunarchive -d` (the plan's step-6 table): `big.bin.xz` 277 ms against `xz -dc -T0` 963, `big.bin.bz2`
1.95 s against `pbzip2` 29.4, the pbzip2-made file 2.67 s against 3.70, the pzstd-made file 189 ms against `pzstd -dc`
242 (it tied before Disk wrote one file's pieces in order: Disk/RESULTS.md).

## 2026-11-25, latest: Errors, `Compressor`, detection, and limits that aren't reservations (open items 27, 25, 24, 15; baselines `api-before` → `api-after`)

- **Errors (27).** `BytesError` gains `checksumMismatch` (a stored check value fails: gzip/zlib/bzip2/xz/Zstandard
  checksums and CRCs) and `unsupported` (valid data using what no decoder here does: Zstandard dictionaries, zlib's
  preset dictionary, xz filters other than LZMA2, fields a format reserves for later versions, Brotli's large window;
  and streaming a whole-buffer format). `mismatch` keeps stated sizes; `invalidValue` is corrupt data;
  `insufficientData` is truncation (documented, no new case). Still payload-free: one byte. NativeZip reports
  `unsupported` as `ZipError.unsupportedData` (nunzip's exit 81), HTTPBytes as `unsupportedCoding`.
- **`Compressor` (25).** Public `init(for:)`, `releaseMemory()`, `compressAll(_:) -> [UInt8]`,
  `CompressionFormat.maximumCompressedSize(forByteCount:)` (tested at every size 0–300, block sizes, and 300 KB of random
  bytes, every format), `zstdForHTTP` both ways (HTTPBytes uses them). One parameter rule: high levels run as the
  highest; negative levels and bad windows trap in the encoders and throw in `Compressor` (`unsupported` for negative
  Zstandard levels, libzstd's fast ones). SocketStream moved onto `Compressor`/`Decompressor` and gained zstd.
- **Detection and gzip headers (24).** `DecompressionFormat(detecting:)` (gzip, zstd, xz, bzip2, zlib, LZFSE, framed
  LZ4, LZBITMAP, LZRAVEN; `detectionByteCount` 6; zlib's test passes 1 in 1,000 random inputs, measured). `GzipHeader`
  public: `parse(_:)` reads every field (checked against the system `gzip -N`), and `DeflateEncoder`/
  `ParallelDeflateEncoder` write a custom one (whole, streamed into 1-byte pieces, in parallel).
- **`decompressAll(_:maximumSize:)` (15).** Without `decodedSize`, the array starts at a size the stream states, or four
  times the input (at least 64 KiB), and grows fourfold by decoding again; `maximumSize: .max` traps no more (it
  reserved the limit: "failed to allocate 9223372036854775839 bytes").

**Cost.** Of 983 instruction and malloc rows, 910 are within 1%. The others: reference libraries' rows (Compression,
Security, libzstd, untouched) and 64-byte coder rows under 30 K instructions, which vary ±1–4% between processes; parallel
DEFLATE −6% (threads). One real, small change: DEFLATE encoding costs about 65 instructions more per stream (64-byte
streams: 54,435,148 → 54,500,178 for 1,000 at level 6, +0.12%; 4 KB streams +0.03%), constant per stream and outside
every loop; not located (not the custom header's delivery, which is inlined behind a counter, nor its writing, which
is out of line). Mallocs: unchanged everywhere (custom gzip headers too, after the review: 0 per stream). zstd against
libzstd 1.6.0 (harness, after): unchanged, ahead on every row sampled (encode −0.4 to −34%, decode −4 to −23%).

SocketStream, in memory, 10,000 packets of 64 B with TLS records (`api-before` → `api-after`): DEFLATE and Brotli
through `Compressor`/`Decompressor` take the same instructions as through their own encoders (34 M/13 M, 41 M/26 M);
zstd, new: protect 29 M instructions, 2.23 ms (DEFLATE 34 M, 2.97 ms), unprotect 18 M, 1.18 ms (DEFLATE 13 M, 1.03
ms); 0 mallocs, every pipeline.

## 2026-11-25: zstd against libzstd 1.6.0 (open items 10, 11, 13a; baselines `zstd-before` → `zstd-after`)

The encoder's search loops, block writes, and entropy stage, and the decoder's raw blocks, measured cycle for cycle
against Homebrew's libzstd 1.6.0 in a scratch harness: what changed, why, and the full tables are in
`Benchmarks/RESULTS-zstd-encoder.md` ("Against libzstd 1.6.0"). Frames are still libzstd's byte for byte (two
pre-existing mismatches fixed: tied Huffman symbols, and a frame after a throwing `compressAll`). In the suite (`Zstd
.*`, p50; the libzstd rows unchanged, so they're the control):

| Benchmark | Bytes instructions before → after | libzstd | Bytes µs before → after | libzstd µs |
|---|---:|---:|---:|---:|
| L1 dickens (9.7 MB) | 354 M → 304 M (−14.1%) | 296 M | 25,000 → 23,000 | 24,000 |
| L1 mozilla (48.8 MB) | 1,286 M → 1,121 M (−12.8%) | 1,083 M | 94,000 → 86,000 | 87,000 |
| L1 x-ray (8.1 MB) | 130 M → 122 M (−6.2%) | 124 M | 12,000 → 11,000 | 12,000 |
| L3 dickens | 379 M → 346 M (−8.7%) | 340 M | 47,000 → 45,000 | 46,000 |
| L3 mozilla | 1,574 M → 1,413 M (−10.2%) | 1,387 M | 135,000 → 131,000 | 132,000 |
| L3 x-ray | 512 M → 444 M (−13.3%) | 438 M | 43,000 → 39,000 | 40,000 |
| L3 xml (5.1 MB) | 72 M → 66 M (−8.3%) | 65 M | 8,016 → 7,414 | 7,524 |
| L3 body Main.js 4 KB | 192,000 → 171,000 (−10.9%) | 167,000 | 11 → 10 | 10 |
| L3 body dickens 64 KB | 2,933,000 → 2,636,000 (−10.1%) | 2,591,000 | 254 → 250 | 257 |
| L3 random (1.0 MB): raw blocks | 1,932,000 → 1,201,000 (−37.8%) | 1,560,000 | 137 → 82 | 122 |

Every `Zstd encode` row's Bytes instructions fell 3–14% (random −38%). Decode rows' instructions are unchanged (within
the suite's rounding) and their times within ±3%, but for random input's raw blocks: 97 → 75 µs (−22.7%; libzstd 96)
at +4.4% instructions, the copy and XXH64 fused into one pass (`XXHash64.copyAndUpdate`). The suite's body rows repeat one body, which the branch
predictor learns (see the zstd record): the harness's varied-body rows are the comparison to trust for 4–64 KB.

Also in this change: tests import every module plainly (no `@testable`, no `@_spi`); what they need is `package`
(`StrideTable`, `UninitializedBuffer`, `BrotliStream.makeCommandTable`, `brotliCommandTable`, `LZBitmapWorkspace`) or
`public` (`ZstdEncoder`'s API, `ZstdDecoder`). Release tests no longer need `-enable-testing`.

## 2026-11-25: buffer leases (open items 6 and 26; measured in NativeAEA, `async-before` → `async-after`)

`BlockBufferPool` hands out `Buffer` leases (`~Copyable`: one reference each, released by the deinit; `share()` for
another, `detach()` for a holder that keeps the index in a copyable value, such as a job's staging buffer), and its
free list is BytesAsync's `AsyncIndexPool`. `DecodedBlock` is noncopyable and carries its lease; `peek()` hands out a
reference of its own; the decoders release theirs on every way out by scope, and publish by `detach()`; the
consumer's wait is `wait(in:_:)` on the standard library's `Continuation` (one consumer: a precondition). The engine's
rows are NativeAEA's extraction and listing: instructions, mallocs, and resident peaks equal, times −2.7% to +1.1%
(`NativeAEA/RESULTS.md`). Tests: `leasesReleaseTheirBuffers`, `peekingKeepsTheConsumersReference` (fails if `peek`
adopts the slot's reference), `smallestPoolsFinish` (one decoder, no extra buffers).

## 2026-11-25, later: SHA's blocks as a typed view (open items 3 and 17; baselines `scan-before` → `scan-after`)

BytesCrypto's SHA block functions read whole blocks through Bytes' new `RawSpan.chunks(of:)` (a typed view, elements
read by `bitCast`) instead of four or eight checked offset loads, each of which kept a compare and a branch. A
precondition keeps the whole-blocks contract (a partial block trapped in a checked load before; a view would drop it).
Loops: SHA-1 132 → 107 instructions a block, SHA-256 126 → 100, SHA-512 489 → 462 (no compares left). The portable
block functions' word reads became vector byte swaps (`rev32`) with no checks. Bytes' record has the scans
(`../Bytes/Benchmarks/RESULTS.md`, 2026-11-25).

| Row (Bytes) | Instructions before | after | Time before (µs) | after |
|---|---|---|---|---|
| SHA-1 1 MB | 2,167 K | 1,756 K (−19%) | 453 | 453 |
| SHA-256 1 MB | 2,067 K | 1,641 K (−21%) | 468 | 473 |
| SHA-512 1 MB | 4,010 K | 3,789 K (−6%) | 713 | 736 |
| SHA-256 64 B (x16384) | 7,295 K | 6,672 K (−9%) | 818 | 839 (re-run alone; 972 in the full run) |
| HMAC-SHA256 1 MB | 2,068 K | 1,642 K (−21%) | 468 | 471 |
| HKDF-SHA256 32 B (x1000) | 2,576 K | 2,425 K (−6%) | 264 | 263 |

Times don't move: the hash instructions' latency bounds these loops, and the checks ran beside them. AES-GCM's rows are
unchanged: GHASH's `absorbBatches` through a typed view of 128-byte batches lost its 9 compares, but LLVM moved
Karatsuba's middle XOR into general registers (173 instructions against 171, 22 lane moves against 14), so it keeps
its checked loads (a comment says why). XXH64 and CRC-64 read `chunks(of:)` now (`WordReads.words`/`stripes` removed):
the same loops (16 and 27), and XXH64's tail of at most three words unrolled. LZBITMAP's encoder takes its equality
masks with `ByteMatches(_:)`.

## 2026-11-25: Memory given back; positions past 2^32 (survey bugs 4 and 5; baselines `relmem-before` → `relmem-after`)

From `Writeups/Bytes-Survey-2026-11-24.md`: a reused `Decompressor` never gave memory back (a 96 MiB zstd stream raised
the footprint 131 → 227 MB, and it stayed after a reset to gzip and after dropping the decoder), and Brotli's encoder
positions wrap past 4 GiB in one stream, untested, as was gzip's length past 2^32. M1 Max, one agent; instruction counts
judge the rows.

**Why the memory stayed** (probes in `~/Scratch/release-memory.noindex/`, phys_footprint from `proc_pid_rusage`): malloc
keeps a freed large block for its next allocation, still counted. A touched 96 MiB block freed: 97 MB stayed, after 1.5 s
too, and `malloc_zone_pressure_relief` released 0; four freed blocks, 385 MB stayed. `munmap` of a mapped block dropped
it at once. Giving pages back with `madvise` instead was rejected: `MADV_FREE_REUSABLE` + `MADV_FREE_REUSE` cost
~220 µs per 8 MB (touched or not), and a block freed while reusable came back from malloc with uncounted, discardable
pages.

**The change.**
- `CodecMemory` (Workspace.swift): `CodecWorkspace` and `GrowableWorkspace` allocations of **9 MiB or more are mapped**
  (`mmap`, zero-filled, `munmap` on free); smaller ones stay with malloc. The threshold keeps HTTP's windows (RFC 9659's
  8 MiB plus a 128 KiB block, made per message) and every codec's tables (bzip2's 7.8 MB is the largest) on malloc's
  reuse; mapped are the windows of large dictionaries: zstd's past 8 MiB (up to its 128 MiB limit), raw LZMA's and xz's
  from `xz -5`/`-6`'s 12 MiB (an xz stream that states its size gets a window of that size). Dropping a decoder now gives
  such a window back. (First 16 MiB; the review measured an `xz -6` stream's 12 MiB window giving back nothing, so it
  came down to just above HTTP's.) Mapped memory isn't counted by package-benchmark's malloc gates and reads as zeros under
  `MallocScribble`.
- `Decompressor.releaseMemory()`: drops every format's state, keeping `format`; the next `reset(for:)` or `reset()` makes
  it again (5–44 K instructions a format, the "new coder" rows). For holders that sit idle or just decoded a large stream.
  `ChunkedDecompressor.releaseMemory()` forwards and drops its staged input (keeping its two chunk buffers). No client
  calls it yet: NativeZip's decoder slots live for one extraction run (and now give their windows back at its end), HTTP's
  windows are below the threshold.
- Not done: giving a window back automatically at a stream's end (an `madvise` round trip per large stream, or a
  re-mapping and re-faulting of the next one: ~0.8 µs per 16 KiB page, ~5% of decoding that much zstd); `Compressor` has
  no `releaseMemory` yet (its zstd window is a `GrowableWorkspace` too, so a large one is mapped and goes back when the
  encoder is dropped).

**Tests.** `DecompressorTests.releaseMemoryGivesALargeWindowBack`, an exit test (its own process, so parallel tests don't
move the number): a hand-made zstd frame (no content size, 32 MiB window, 300 RLE blocks) streamed; `releaseMemory()`
must drop the footprint by at least 24 MiB, and so must dropping the decompressor after a second decode; then an xz
stream of 12 MiB of zeros (16 MiB dictionary, so a 12 MiB window) must give back at least 8 MiB. Broken once each way:
with the threshold out of reach the zstd check failed, and with 16 MiB the xz check did. `releaseMemoryForgetsEveryFormat`
(every format whole and streamed after a release, `reset()` remaking the kept format; decoding before a reset throws
`invalidValue`), `StreamEndTests.releaseMemoryBetweenAndWithinStreams` (staged and borrowed, mid-stream; after a release
nothing is staged and `nextChunk` throws until a stream starts).

**Review** (an adversarial agent, probes in `~/Scratch/release-memory-review.noindex/`): no defect in the product code
(sizes match on every allocate/free path, the LZMA window exchange included; no call after a release crashes; the Brotli
wrap claim holds, candidates staying inside the buffer through slides and parallel chunks). Fixed from it: the 16 MiB
threshold (above); the streamed half of the Brotli wrap test never slid (200 KB fit the 320 KiB buffer: now 500 KB, the
wrap after the first slide); the release tests would have passed with an empty `ChunkedDecompressor.releaseMemory()`
(now checked), and no test guarded an LZMA/xz window (now the xz case); `streamBase`'s doc on empty slots was exact only
for the one-entry table.

**Brotli's positions.** Read first, then tested: the wrap is harmless. Table positions are `UInt32`, and every comparison
of two is a wrapping difference (`absolute &- entry`), exact for anything a window apart; an entry 2^32 or more back
aliases to a nearer position, but every candidate is a position in the window whose bytes are compared before use (as for
any stale entry), and one position in 2^32 is stored as 0 (read as empty). A libzstd-style correction (moving the
stream's positions down mid-stream) was written and reverted: it changed nothing the tests could see and added code to
the parse. Instead: `BrotliEncoder.setStreamBase(_:)` (package) starts a stream 100,000 bytes below 2^32;
`BrotliEncoderTests.positionsWrapWithinAStream` (qualities 1, 5, 9, one call and streamed through a 2^16 window) decodes
with Google's decoder and ours, within 1% of a fresh encoder's size.

**Long streams** (`LongStreamBulkTests`, release, `BULK_TESTS=1`): 4.5 GiB encoded and decoded a megabyte at a time,
checked byte for byte: Brotli quality 1 (positions wrap 4 GiB in) and gzip level 1 (the trailer's ISIZE is the length
modulo 2^32, checked against the stream's last four bytes, and the decoder accepts it). 11.6 s for both, in parallel.

**Rows** (`../Tools/bench-table . --metric Instructions relmem-before relmem-after`, then `relmem-after-9mib` for the
LZMA, xz, zstd, and coder rows after the threshold came down): every Brotli encode row, parallel Brotli, Brotli pipelines,
zstd and LZMA/xz decode rows (streamed and whole; `xz -6`'s 12 MiB windows now mapped), and the reused-coder rows:
unchanged in instructions (the largest moves, ±2.5%, are on rows under 5 K instructions), LZMA/xz wall times equal or
0–6% lower. Every malloc gate stays 0. One row moves: **"New coder per 64 B stream: LZMADecoder (raw, streamed)"
36 K → 129 K instructions, 3.5 → 11 µs**: a raw stream of unknown size gets a 12 MiB window, now mapped and unmapped
for each new decoder where malloc reused its cached block. Paid only by a client making a decoder per stream of unknown
size with a large dictionary; NativeZip keeps one per slot and states each entry's size, AEA decodes LZMA whole.

**Environment, found on the way:** Homebrew upgraded zstd 1.5.7 → 1.6.0. The `CZstd` precompiled modules were stale
(removed), and every benchmark building `LibZstdEncoder` trapped on its `ZSTD_versionNumber() == 10507` precondition (the
four `Allocations:Zstd_encode*` gates and the libzstd encode rows), so those rows were left out of both baselines. Then
the pin went: the rows' real guard is the setup's byte-for-byte frame check, which passes on 1.6.0. Every zstd row
measured again (baseline `zstd160`): the same frames, libzstd 2–18% fewer instructions for them, ours unchanged, the four
allocation gates 0. Details: `Benchmarks/RESULTS-zstd-encoder.md`, "libzstd 1.6.0". Decode fixtures stay the cached 1.5.7
frames (`ZstdFixtures.cacheKey`; new ones are named for the libzstd that makes them).

## 2026-11-24, E2: masked tables, one file of word loads, docs, the public surface (fix plan D9, D10's rest, D11; baselines `fix-E2-before` → `fix-E2-after`)

M1 Max, the only agent running; the "before" baselines of three packages were saved at once, so their times ran under
each other's builds: instruction counts judge the rows. Intermediate baselines: `fix-E2-d9-deflate`, `fix-E2-d9-lz`,
`fix-E2-zstd-exp` (here), `fix-E2-d9-http` (HTTPBytes). Exact p50s below are read from the HDR histograms (0.1%).

### `MaskedTable` (D9)

Bytes' `MaskedTable<Element>` (Bytes/Benchmarks/RESULTS.md, "E2"): a power-of-two table indexed by any integer, masked
into it, in whole 64-byte lines so group fills can't be misaligned. Applied where it measured equal or better:

- **DEFLATE's match tables** (`hash3`, `hash4`, `chains`: `MaskedTable<Int16>`, filled a `SIMD32<Int16>` at a time).
  The chained parsers (levels 2–9) index `hash3[h3]`, `chains[node4]` with no hand masks and no span counts: their spans
  went through `@inline(never)` functions with their counts unknown, so every access was checked. Level 1's bucket
  table keeps its span view with the count stated: indexed through the table (`hash << 1`, `(hash << 1) | 1`), LLVM
  merged the hash's mask into the table's after the shift, and a mask stayed on every insert (+5% at level 1; three
  forms tried: the table's mask alone, the hash masked once before the loop, the doubled hash carried as the bucket).
  Unallocated tables (levels 0–1) are one entry, one 64-byte line, where `StrideTable` allocated a byte.
- **LZFSE's and LZVN's match lines**: `LZMatchTable` holds a `MaskedTable<LZMatchTable.Line>` (32-byte lines of four
  positions and four values) and is cleared with `fill`; `insert(_:at:position:value:)` takes the lines as a span, which
  each encode binds once with its count stated. The table itself passed `inout` had its base reloaded at every searched
  position (LZFSE +1.2% on dickens); bound once, the base stays in a register and the `and` that `table + hash << 5`
  needed is gone (`lsr #18; add x, base, x, lsl #5`). Byte for byte Compression's and the reference's, as before.
- **Not Zstandard's tables.** Its hash log is chosen per frame, so the mask is a run-time value the hash's
  `>> (64 − bits)` can't be proved under. Measured with the best case emulated (a masked pointer, base and mask in
  registers) before moving the tables out of the workspace: +1.2 to +5.4% on every encode row (median +3.6%; L1 dickens
  +4.2%, L3 x-ray +5.4%). They stay as `unsafe table[hash]` over the workspace.
- **Not Brotli's bucket rings** (as the plan said: a bucket is a ring, not one entry).
- `StrideTable` and `UninitializedBuffer` stay here: `MaskedTable` keeps the group-fill guarantee by allocating whole
  64-byte lines, so moving them to Bytes wasn't needed, and their clients (LZMA's model, LZBITMAP's workspace, the
  windows and staging buffers) are all codecs.

| Rows (instructions, p50) | Before | After | Change |
|---|---:|---:|---:|
| Deflate 9 dickens (9.7 MB) | 2,315,255,808 | 2,098,200,576 | −9.38% |
| Deflate 9 Main.js (3.8 MB) | 691,535,872 | 627,048,448 | −9.33% |
| Deflate 6 dickens | 1,308,622,848 | 1,220,542,464 | −6.73% |
| Deflate 6 JSON (119.0 KB) | 10,149,888 | 9,461,760 | −6.78% |
| Deflate 6 samba (20.6 MB) | 1,870,659,584 | 1,780,482,048 | −4.82% |
| Deflate 6 x-ray (8.1 MB) | 957,874,176 | 915,406,848 | −4.43% |
| Deflate 6 xml (5.1 MB) | 340,000,768 | 332,922,880 | −2.08% |
| Deflate 6 JSON (1.6 KB) | 172,160 | 166,144 | −3.49% |
| Deflate 6 small streams 50 × 4 KB | 23,887,872 | 22,790,144 | −4.60% |
| Deflate 6 small streams 1000 × 64 B | 54,788,096 | 54,427,648 | −0.66% |
| Deflate 1 dickens | 436,207,616 | 429,129,728 | −1.62% |
| Deflate 1 x-ray | 392,429,568 | 386,924,544 | −1.40% |
| Deflate 1 small streams 50 × 4 KB | 10,993,664 | 10,919,936 | −0.67% |
| Deflate 1 small streams 200 × 1 KB | 18,661,376 | 18,710,528 | +0.26% |
| Deflate 1 small streams 1000 × 64 B | 46,235,648 | 46,530,560 | +0.64% |
| LZFSE encode dickens (9.7 MB) | 977,797,120 | 940,572,672 | −3.81% |
| LZFSE encode xml (5.1 MB) | 228,458,496 | 220,987,392 | −3.27% |
| LZFSE encode samba (16.0 MB) | 950,009,856 | 923,795,456 | −2.76% |
| LZFSE encode x-ray (64 KB × 16) | 83,230,720 | 82,575,360 | −0.79% |
| LZFSE encode mozilla (64 KB × 16) | 58,753,024 | 58,884,096 | +0.22% |
| LZFSE encode random (64 KB × 16) | 68,747,264 | 69,795,840 | +1.53% |
| LZVN encode xml (5.1 MB) | 263,847,936 | 258,473,984 | −2.04% |
| LZVN encode samba (16.0 MB) | 1,048,576,000 | 1,031,798,784 | −1.60% |
| LZVN encode dickens (64 KB × 16), reference parse | 110,297,088 | 109,248,512 | −0.95% |
| LZVN encode x-ray (8.1 MB) | 1,141,899,264 | 1,133,510,656 | −0.73% |

Every DEFLATE and LZVN row, and every LZFSE row but two, ran fewer instructions. The two exceptions are register
allocation: LZFSE on random input (no matches, so every position goes round the no-candidate path) runs exactly one more
instruction per position (1,048,576 for 2^20 positions), a fifth phi copy on the loop's back edge where the old code had
four; mozilla's 64 KiB chunks +0.2%. DEFLATE level 1's small streams run entirely in the per-position slow path, where one
value is now reloaded from the stack: +300 instructions per 64-byte stream (+0.6%). Kept: the table changes are
−1 to −9% everywhere else. Times aren't comparable (the "before" run shared the machine with two other packages'
builds); the level 6 and 9 rows' wall times moved −2 to +1%, the loops being latency-bound, as before.

### One file of word loads (D9)

`WordReads.swift`: the encoders' unchecked little-endian loads from a span (`load32`, `load64`, `byte`) and from a pointer
(`load32`, `load64`), and the checksums' checked word views (`words(_:)`, `stripes(_:)`, `value(_:)`). Clients: DEFLATE
(its short-named wrappers forward to it), Brotli (which borrowed `DeflateCompressor.load64` and `byte`), LZFSE, LZVN,
XXH64, CRC-64; `LZHash` keeps only the hash. Checked by building the module before and after and comparing every
function's instruction count (objdump over the merged object): identical. Two first tries weren't, and changed:

- XXH64's rounds through a helper taking the 32-byte stripe and returning its four words: +3 instructions a stripe (the
  stripe loaded into two vector registers and its lanes moved out). The `bitCast` stays at the use; only the view moved.
- Zstandard's `ZstdMatchInput.load32`/`load64` through the shared pointer forms: one of its 16 specialized match finders
  (`fastSelect6`) came out with its registers allocated differently, 483 instructions for 482, with `@inline(__always)`
  and `@inline(always)` alike. Zstandard keeps its own two loads.

### Docs (D10's rest)

- Brotli's quality and DEFLATE's level ranges, as they run: `CompressionFormat.brotli` says 0 runs as 1;
  HTTPBytes' `HTTPContentEncoder.init` says DEFLATE's 0 stores and levels above a coding's highest run as it. The coders'
  own docs (`BrotliEncoder`, `DeflateEncoder`, the parallel encoders) already did.
- `HTTPContentEncoder.reset()` ("keeping the encoder's memory") and HTTPBytes' carry comment (902 bytes, from the formats'
  units) were already right: A3 and D10's first part fixed them.
- NativeAEA/FORMAT.md: the root header's segment size refused over 256 MiB (`aea`'s largest; why), and a `T` time's
  nanoseconds below 10⁹.
- ARCHITECTURE.md (here and NativeAEA's) checked name by name against the code after E1's renames (every code name in
  backquotes looked up in the sources): only NativeAEA's mention of `decompressXZ`, already marked as the old name, and the
  benchmark `SegmentDecoder` line, now updated (below). §4 records `MaskedTable` and the narrowed surface.

### The public surface (D11)

First the plan's precondition: **NativeAEA's benchmark `SegmentDecoder` decodes through `Decompressor`**
(`DecompressionFormat(aeaSegment:)`, `decompressAll(_:into:decodedSize:)`), not the seven decoders by name.
`Decode segment 0: synthetic: bytes` 1,189,085,184 → 1,190,133,760 instructions (+0.09%), 0 mallocs both.
`Make segment decoder: synthetic: bytes` 13,032 → 6,648 instructions and 2 → 1 mallocs: `Decompressor` makes the
whole-buffer decoder on first use, so the row now measures less of it.

Then AGENTS.md's recipe: the symbol graphs of BytesCompression, BytesCompressionAsync, and BytesReferenceCodecs; every
public name looked up in the sources of every client (NativeZipArchive, NativeAEA, Disk, HTTPBytes and its Benchmarks,
SocketStream, MQTT, BinaryParsingComparison, BytesProbe; the Nunarchiver app imports none of these modules), then in
this package's tests and benchmarks; changed; every client built (and SocketStream with its PR toolchain); what the
compiler refused put back.

| Declared public symbols | Before | After |
|---|---:|---:|
| BytesCompression | 322 | 159 |
| BytesCompressionAsync | 110 | 110 |
| BytesCompressionAsync's extensions of BytesCompression's types | 6 | 2 |
| BytesReferenceCodecs | 23 | 17 |

- **`package`**: the decoders and encoders no other package names (`BZip2Decoder`, `LZMADecoder`, `LZMA2Decoder`,
  `XZDecoder`, `ZstdDecoder`, `LZ4Decoder`, `LZFSEDecoder`, `LZVNDecoder`, `LZBitmapDecoder`, `LZRAVENDecoder`,
  `LZFSEEncoder`, `LZVNEncoder`, `LZBitmapEncoder`, `ParallelBrotliEncoder`) with their members; `CRC64`, `XXHash64`,
  `ZstdFrameHeader`, `DeflateVariant`, `GzipHeader` (and `DeflateDecoder.variant`, `historySize`, `gzipHeader`,
  `init(variant:)`); `DecompressionFormat.isStreamable`, `historySize`; `LZMAProperties`' three bit counts;
  `ZstdEncoder`'s parameters, initializers, and `memoryUsage`; the parallel codecs' `compressAllConcurrently` and
  `decompressAllConcurrently`; `Zlib.fullFlush`, `decompressMembers`, `AppleCompression.lzvnRaw`.
- **`internal`**: `DecompressionFormat.endIsFinal`, the parallel codecs' `laneCount`, `maximumChunkSize`,
  `minimumSegment`, `ZstdEncoder.includesChecksum`, `GzipHeader.extraFlags`, three unused zlib constants.
- **Kept public, and why**: `ZstdEncoder` and its `Parameters` for `Parameters.httpWindowLog` (HTTPBytes), and
  `compress(_:into:flush:)` and `reset()` because the public type's conformance to `ByteTransform` needs public
  witnesses; `Zlib.defaultLevel` and `defaultStrategy`, default arguments of public functions; `PBZError`'s cases (an
  enum's cases take its access); the DEFLATE and Brotli coders (SocketStream's stages) and the parallel DEFLATE coders
  (NativeZip, Disk); BytesCompressionAsync's engine as it was: its public, inlinable initializers (which clients call
  through typealiases: `SegmentStream(stage:…)`) reach `BlockPoolSizing`, `BlockBufferPool`'s initializers, `BlockKind`,
  `BlockContext`, and `BlockStage`, so narrowing them means `@usableFromInline` on each, for no client's benefit.
- `DecompressionFormat.zstd(maximumWindowSize:)`'s default is now written `1 << 27`: a public case's default can't name
  the package `ZstdDecoder.defaultMaximumWindowSize`. Test `formatsDefaultWindowIsTheDecoders` checks they agree.

Instructions: of the 294 rows in `fix-E2-after`, the D9 rows above moved; every other row is within ±0.3% but six
coder-construction rows under 20 K instructions (±0.4 to ±2.5% both ways, `Reused coder, 64 B stream: LZVNEncoder`
−2.5%, `DeflateDecoder` +1.7%: rows that small vary that much between processes). Zstandard's 66 encode rows, Brotli's,
XXH64's, and CRC-64's are within ±0.3%. HTTPBytes' HPACK and QPACK rows: 27 of 28 equal, one +0.05%.

### Tests

- Breaks, each once: `MaskedTable`'s mask halved, `MaskedTableTests` 44 issues; DEFLATE's chain write at `current + 1`,
  `DeflateEncoderTests` 2 issues; LZ lines written at `hash ^ 1`, LZVN's and LZFSE's encoder suites and their parity
  suites (3,110 and 3,376 issues); `WordReads.load64` and `value(_:)` big-endian, XXHash64Tests (884), BrotliEncoderTests
  (189), the LZMA/xz suite (1,004, through CRC-64), DecompressorTests (2); HTTPBytes' ring read at `number + 1`, HPACK and
  QPACK example and round-trip suites (17, 83, 11).
- Default sets, all passing: BytesCompression 372 tests in 66 suites; Bytes (390 in six bundles, `MaskedTableTests`
  new); NativeZipArchive 65; NativeAEA 81; Disk 72; HTTPBytes (268 in six bundles, the four known issues as before);
  MQTT 20; SocketStream through `Tools/toolchain SocketStream test`; Nunarchiver's 35 in 5 suites (`./build.sh` build
  and test, exit 0, signed ad hoc: AGENTS.md's flags, no team certificate here).
- Bulk, release: DeflateEncoderBulkTests, LZBitmapEncoderBulkTests, LZCompressionParityBulkTests, LZEncoderBulkTests,
  ParallelDeflateBulkTests, PipelineBulkTests, ZstdEncoderBulkTests (26 tests in 7 suites); HTTPBytes' HPACK and QPACK bulk
  suites (10 tests in 7 suites).
- Zero-allocation gates (`thresholds check --filter 'Allocations:(Inflate|Brotli|Zstd|LZ|BZip2|Decompressor|Pipeline|Deflate|LZBITMAP|LZFSE|LZVN|LZMA).*'`):
  equal to the thresholds. HTTPBytes' `Allocations:` rows (it keeps no thresholds files): 0 mallocs.
- No warnings: `swift build --build-tests` in Bytes, BytesCompression, NativeZipArchive, NativeAEA, Disk, HTTPBytes and
  its Benchmarks (but the C references' own, in `TestData/`), MQTT, BinaryParsingComparison, BytesProbe; SocketStream
  with its PR toolchain (but its manifest's `-dyld_env` warning, as before).

## 2026-11-24, E1: making decoders, one spelling for whole buffers, LZMA's exact limit, `limitExceeded` (fix plan C4's decoders, D2, D4, D3; baselines `fix-E1-before` → `fix-E1-after`)

M1 Max; the machine also ran test suites during some runs: instruction counts judge the rows.
`Writeups/BytesCompression-Review-2026-11-23.md` §2.4 (the decoders, and the LZFSE and Zstandard encoders), §3.6, §3.8,
and §3.7.

### Making decoders (C4)

Where the instructions went was found with a probe package that makes one coder in a loop, under `Tools/profile`
(inlined frames attributed), before changing anything; zeroing was only part of it.

- **bzip2** (516 K): zeroing its 7.8 MB workspace. Now uninitialized but the 320-byte move-to-front list. Every region is
  written by a block before that block reads it (the proof per region is on `BZip2Workspace`): `tt`'s rows by the
  link pass (each byte's rows are its runs' targets), `back`, the runs and then the block's bytes, the segment walk's
  pages and records, the Huffman tables (every entry the decode reads), selectors, counts, starts, and lengths. The list
  stays zeroed because 16-byte loads of it reach past the symbols a block's header wrote (never selected: indices are
  below the symbol count). One read did reach unwritten memory with its value unused: the segment copy loaded the next
  page's link after a segment's last piece (a page that may not be full, so never linked); it now loads it only while
  the segment goes on.
- **Brotli** (124 K): 79% was computing the 704-entry insert-and-copy table per decoder. It's a literal now
  (`brotliCommandTable`, BrotliTableData.swift, generated from `Brotli`'s length tables; `makeCommandTable()` is kept as
  its derivation and `ConstantTableTests` checks the literal against it), copied into each decoder: the fast loop reading
  the global itself ran 1.1–1.7% more instructions on every decode row (dickens q5 286 M → 291 M), so the decoder keeps
  its copy. The window (512 KB) and the table arena (256 KB) are uninitialized: each is read only where written (the
  arena's tables are built whole before a symbol is decoded with them). The literal context map (16 KB) stays zeroed: as
  an `UninitializedBuffer` (written for the meta-block's block types before a literal is read) it saved its fill, but
  the q11 decode rows ran 0.4% more instructions (Main.css 4,669 K → 4,686 K; back to 4,669 K zeroed), mechanism not
  chased.
- **DEFLATE** (50 K): building the fixed code's two tables was over 90%. They're built once per variant (DEFLATE and
  Deflate64 differ in length code 285 and distance codes 30–31), in a lazy `static let`, and copied in (12 KB). The
  window (160 KB) and the tables (24 KB) are uninitialized: a decode reads only entries `HuffmanTable.build` wrote (all
  of a code's root and subtables), and the window only where this stream wrote it.
- **Zstandard** (23 K): zeroing 156 KB and building the predefined tables. The constants (predefined tables, codes)
  are built once and copied in (2.5 KB); the literal buffer (128 KB), Huffman table, and sequence tables are
  uninitialized (each built whole before use: the weights fill a Huffman table's `1 << width` entries,
  `buildSequenceTable` all `1 << log`); the scratch (2 KB) is zeroed.
- **LZRAVEN** (62 K): filling the initial model a `UInt16` at a time. The uniform distributions are one 32-byte store
  each (`stp`, a stepping pointer), `isMatch` 8 entries a store; the states and the working model aren't initialized
  (`reset()` copies the model in at every buffer's start; each block's `start()` writes all eight states).
- **LZBITMAP** (17 K): computing the 256 bitmaps' shuffles (42%) and zeroing the workspace (33%). The shuffles are
  computed once (a lazy `static let`) and copied in (4 KB); the rest is uninitialized (each chunk writes what it reads).
- **LZFSE decoder** (7 K): the 40 KB literal buffer uninitialized (written by a block's literal decode before its
  matches read it); the tables stay zeroed.
- **LZFSE encoder** (61 K): its 280 KB workspace uninitialized (a block writes its literals, triples, counts, frequencies,
  encoding entries, and block buffer before reading them). Its 512 KB match table must start at zero (an entry of 0 is
  out of reach), so it stays zeroed, and so does the **LZVN encoder**'s, its only allocation: unchanged.
- **Zstandard encoder** (127 K): the hash and chain tables (768 KB at level 3) must start at zero; the block's own
  regions (sequences and their codes, literals, staging: 608 KB) are written before they're read and are uninitialized.
- **Not done: lazy windows.** Allocating DEFLATE's and Brotli's windows on the first streaming call saved 1–2 K
  instructions a decoder, but made one more malloc for streaming users (an empty placeholder, then the window: HTTPBytes'
  per-body decoders 4 → 5 mallocs); uninitialized memory costs nothing until touched, so the windows are allocated
  eagerly again.

| `New coder per 64 B stream` (instructions, 3 significant digits) | Before | After | Change | Reused coder |
|---|---:|---:|---:|---:|
| BZip2Decoder | 516,000 | 18,000 | −96.5% | 16,000 |
| BrotliDecoder | 124,000 | 44,000 | −64.5% | 26,000 |
| DeflateDecoder | 50,000 | 11,000 | −78.0% | 4,081 |
| ZstdDecoder | 23,000 | 5,599 | −75.7% | 2,271 |
| LZRAVENDecoder | 62,000 | 13,000 | −79.0% | 5,439 |
| LZBitmapDecoder | 17,000 | 5,031 | −70.4% | 1,753 |
| LZFSEDecoder | 7,135 | 4,795 | −32.8% | 1,735 |
| LZFSEEncoder | 61,000 | 43,000 | −29.5% | 5,647 |
| ZstdEncoder level 3 | 127,000 | 88,000 | −30.7% | 21,000 |
| LZVNEncoder (its one table must start at zero) | 41,000 | 41,000 | 0 | 5,611 |

Output is unchanged: the default set and the touched codecs' bulk suites (below) pass with
`MallocPreScribble=1 MallocScribble=1`; a probe confirmed that pair fills fresh 64-byte-aligned allocations of 64 B to 8 MB
with 0xAA (`MallocPreScribble=1` alone left them zero). Breaks, each once: a changed command-table entry fails
`ConstantTableTests` and the Brotli decoder suite (6 issues between them); DEFLATE's fixed tables not copied, 281
issues; Zstandard's constants not copied, 167 issues (under scribbling). The zero-allocation gates
(`Allocations:(Inflate|Brotli|Zstd|LZ|BZip2|Decompressor|Pipeline|Deflate).*`) are still at zero.

### One spelling for whole buffers (D2)

- `decompressAll(_:into:decodedSize:)` everywhere: bzip2's, LZBITMAP's, and LZRAVEN's `(_:decodedSize:into:)`, and
  LZ4's `decompressRaw(_:decodedSize:into:)` (now `(_:into:decodedSize:)`), as `Decompressor`'s was.
- `LZBitmapEncoder.compress(_:into:)`, the one whole-buffer `compress`, is `compressAll(_:into:)`.
- Whole-buffer encoders all return nothing: LZFSE's and LZVN's `compressAll` returned the bytes appended, which the
  output span's count says; seven of the ten (Brotli, DEFLATE, Zstandard, both parallel encoders, `Compressor`, LZBITMAP)
  returned nothing.
- `LZMA2Decoder`'s four entries, `decompressXZ`, `decompressLZMA`, `decompressLZMA2`, `decompressLZMAFile`, are
  `decompressAll(_:into:)` (`.xz` files: the one another package uses), and `package`
  `decompressAll(_:properties:into:decodedSize:maximumSize:)` (raw LZMA: `Decompressor`, the benchmarks) and
  `decompressAll(_:dictionarySize:into:)` (raw LZMA2: the tests). The `.lzma` file reader (a 13-byte header, then raw
  LZMA) had only tests as clients; it's theirs now (LZMADecoderTests).
- `Decompressor.decompressAll(_:maximumSize:decodedSize:)`: a whole stream into a new array, reserved once
  (`decodedSize`, or `maximumSize` without it) and decoded into in place through `append(addingCapacity:)`: nothing
  zeroed or copied. NativeAEA's XIP reads its TOC and `Metadata` with it, where it zero-filled an array and checked the
  size again itself. Test `wholeIntoNewArrays` (every format, at its size and up to a maximum, a maximum a byte short, a
  size above the maximum); with the size-above-maximum check removed, 18 issues.
- Callers moved: the benchmarks, tests, NativeAEA's `SegmentDecoder`, XIP; docs (ARCHITECTURE.md, LZRAVEN-FORMAT.md,
  NativeAEA's ARCHITECTURE.md, Bytes' OPTIMIZATION.md).

### LZMA's exact limit (D4)

`.lzma(properties, uncompressedSize:, maximumSize:)` (was `sizeHint:`, which only capped the window): the most a
stream ending with its marker may decode to. `LZMADecoder` stops its loops at the maximum and, there, decodes only the end
marker; the whole-buffer path limits its output the same way; a match that would cross it, or any symbol at it but the
marker, throws `BytesError.limitExceeded`, and nothing past the maximum is written (what was decoded since the last
delivery isn't delivered: the call throws). `DecompressionFormat.zipLZMA` passes a ZIP entry's size as the maximum, and
NativeZip's own counting is gone (NativeZipArchive/Benchmarks/RESULTS.md). The window is the maximum's size (it was the
hint plus 64 KiB and two longest matches). Tests `lzmaMaximumSizeStopsAtTheFirstBytePast` (streamed and whole, maximums
from 0 to the size less one, and the size), the LZMA streaming suite's size-hint test; with the maximum ignored, 22
issues.

### `limitExceeded` (D3)

`BytesError.limitExceeded` (Bytes) for limits the caller set: Zstandard's `maximumWindowSize` (and the package
`ZstdDecoder.decompress(_:maximumSize:)`), LZMA's and xz's `maximumDictionarySize` and a window a known size capped
(`LZMAWindow.makeRoom`), LZMA's `maximumSize`, and the array one-shot's `maximumSize`. `insufficientCapacity` stays the
output's room. The parallel inflate budget isn't a limit: its last throw is the in-place decode's
`insufficientCapacity`, the output's room, as the sequential decoder's (unchanged). HTTPBytes maps the case to `tooLarge`
instead of reading `freeCapacity` (HTTPBytes/RESULTS.md); NativeZip's `zipError` switch (the one exhaustive switch over
`BytesError` in the repository) takes it; `ZipError` and `AEAError` keep it as a decoding error. Tests that expected
`insufficientCapacity` from these limits (the Zstandard window in `DecompressorTests` and `ZstdDecoderTests`, xz's
dictionary limit and size hint) now expect `limitExceeded`.

### Instructions elsewhere

Of the 272 other instruction rows saved (every decode row of the formats touched, the LZFSE, LZVN, and Zstandard encode
rows, LZMA's small streams, `Decompressor`, the TLS + inflate and Brotli pipelines), 269 are within ±0.3% (Brotli's
decode rows equal, after the two Brotli changes above were found by them). The three that aren't are under 120 K
instructions, where processes differ by that much: `Pipeline TLS + brotli receive JSON (1.6 KB)` 58 K → 59 K, `Zstd
encode L3 body xml 4 KB` 117 K → 118 K, `LZ4 raw decode JSON (1.6 KB)` −0.7%; and the reused-coder rows under 6 K move
±0.5–4% both ways (`LZMA2Decoder` −4.1% with its code unchanged). Mallocs: equal everywhere. NativeZip's rows equal;
HTTPBytes' decoders made per body: gzip −0.8 to −0.9%, `br` −4.3%.

### Tests

- Default set: 371 tests in 66 suites pass; Bytes, Disk, MQTT, NativeZipArchive, NativeAEA, HTTPBytes, SocketStream
  (`Tools/toolchain SocketStream test`), Nunarchiver's tests (35 in 5 suites, after removing stale `Bytes`,
  `BytesCrypto`, `BytesFoundation`, `BytesTestSupport`, and `DiskTestSupport` modules from its derived data: AGENTS.md's
  lesson) pass; every package builds its tests without warnings (but SocketStream's manifest's `-dyld_env` linker-flag
  warning, as before).
- Bulk, release (`BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`), with `MallocPreScribble=1
  MallocScribble=1`: BrotliDecoder, BZip2, BZip2Streaming, Deflate64, DeflateDecoder, GzipMembers, LZBitmapDecoder,
  LZBitmapEncoder, LZCompressionParity, LZEncoder, LZMA, LZMAStreaming, LZRAVEN, ParallelInflate, ParallelInflateSegment,
  Pipeline, StreamEnd, StreamingUnit, Zstd, ZstdEncoder: 64 tests in 20 suites pass (and 56 in 17 after the construction
  changes alone).

## 2026-11-24, later: `PBZ.header`, HTTP's decoding knowledge, one DEFLATE decoder, shared in-order delivery, the carry region (fix plan D1, D5, D6, D8, D10's parts; baselines `fix-D-before` → `fix-D1-after`, and `fix-D6-old-N`/`fix-D6-new-N`)

M1 Max, shared with another agent's builds: instruction counts judge the rows.
`Writeups/BytesCompression-Review-2026-11-23.md` §3.3, §3.9, §3.10, §3.12, and §4's parts in these files.

**D1: `PBZ.header(_:)`.** A stream's compression and block size from its first bytes, `nil` when they don't start a
`pbz` stream (no magic, fewer than 4 bytes, an unknown letter), `PBZError.headerCutShort` when they start one but end
within its 12 bytes (`PBZ.blockSize` threw `.header` for that), `.header` for a block size of 0 or over 256 MiB.
NativeAEA's three readers (the first AEA segment, an `.aar`, a `.xip`'s content) each detected, checked the length, and
read the size; now each calls it. `PBZ.blockSize(_:)` is gone (`header` is its one caller's form); `compression(_:)`,
`blockSizes(_:index:blockSize:available:)`, and `blockHeaderSize` are `package` (BytesCompressionAsync's inlinable
producers and the tests use them; no other package, BytesProbe, or the app does). Test `readsPBZFraming` (every cut
length from 4 to 11 bytes, 3 bytes of magic, an unknown letter, block sizes 0, 256 MiB, and one over).

**D5: HTTP's decoding knowledge here, and one DEFLATE decoder.**
- `DeflateFormat(zlibOrRaw:)`: zlib or raw DEFLATE by the first two bytes (method 8, a window of at most 32 KiB, a
  multiple of 31; `nil` for fewer than two), HTTPBytes' sniff moved here. The decoder's own zlib header check uses the
  same predicate (`ZlibHeader.isDeflate`). Test `zlibOrRawDecidesByTheHeader`: our zlib streams at every level and zlib's
  at every window are zlib, our raw streams at every level are raw (their first block's bits can't make method 8), and
  each rule's edge.
- HTTPBytes asks `DecompressionFormat.allowsConcatenation` whether an end may be followed by more, instead of its own
  list, and maps its codings to formats in one property (HTTPBytes/RESULTS.md).
- `DeflateDecoder.reset(format:)` (`package`; `invalidValue` for zlib or gzip on a Deflate64 decoder): `Decompressor`
  keeps one DEFLATE decoder for raw, zlib, and gzip, and one Deflate64, instead of four. Memory, measured with
  `malloc_zone_statistics` in a probe run alone: a `Decompressor` that has decoded all three containers holds
  189,120 bytes; the three decoders it kept before held 584,384 (−386 KiB, 184 KiB each: a 160 KiB window and 24 KiB of
  tables). Tests `oneDeflateDecoderTakesEveryContainer` (a gzip stream left a third decoded, then zlib whole, raw, gzip,
  two gzip members, and zlib in pieces, twice; the decoder's own resets, Deflate64's refusals), which failed with the
  reset not changing the container (34 issues), and the existing `Decompressor` suites, which reset between containers.
- Instructions: the 96 inflate rows `fix-B-bc-after` (phase B's last baseline, the main tree) and `fix-D1-after` share: 94
  unchanged, one −0.1%, one +0.3%; against `fix-D-before` (this tree, before D): all within ±0.4% but the parallel
  inflate rows of 256 KB (−1%; the old code read the same as the new in the interleaved runs below, 2,650 K sync, so
  `fix-D-before` ran under load) and a 39 K-instruction TLS + inflate row (−2.6%: rows under 100 K vary that much
  between processes). The format became a stored `var` in `InflateStream` (it was a `let`): no row moved. `Allocations:Decompressor_every_format`
  (raw, zlib, gzip, xz, LZMA, LZFSE, LZVN, LZBITMAP through one `Decompressor`) stays at 0 mallocs.

**D6: shared in-order delivery, one stop flag, and the decoder's task-group form.**
- `Mutex.deliverInOrder(claim:copy:record:)` (`ParallelScheduler.swift`): the loop `ChunkScheduler.deliverReady` and
  `InflateDelivery.deliverReady` each had (claim the next piece under the lock while no worker is copying, copy outside
  it, record under it), once; each keeps only its own rule for "ready" and what it records.
- One stop flag, `StopFlag`, per call: `ChunkScheduler`'s own `stopped` atomic (cleared at each call's start) is gone;
  a `ChunkBatch` makes one and hands it to its workers, the synchronous `compressAll` passes none, and the decoder's async
  forms pass theirs as before. `ParallelBlockDecoder`'s stop stays its own: a failure value under its lock that also
  stops an upstream and wakes the consumer, not a flag the workers poll.
- `ParallelDeflateDecoder.decompressAllConcurrently(_:into:)` (BytesCompressionAsync), as both encoders have: the
  segment workers are child tasks of a task group, and the call's sequential parts (the plan, the join and its
  repairs, a sequential decode, gzip's later members) run in a child task of their own, never on the caller's
  executor. The synchronous call is now the same steps (`plan`, `segmentBatch`/`InflateScheduler.work`,
  `joinSegments`, `decompressSequentially`, `decompressMembers`, `package`), with its workers on `concurrentPerform`;
  the call's shared state (`InflateScheduler`: the segment counter, the budget, the delivery) is made once with the
  decoder, so the synchronous call still allocates nothing. Tests: `concurrentFormMatchesTheSynchronousOne` (parallel,
  sequential, gzip members after a parallel first one, repaired segments, a bad CRC, an output a byte short: the same
  output or error, and the same segment count, both ways), `asyncFormMatches` (both async forms), and the cancellation
  suite with the new form (cancelled before the call, and while it runs); the parallel codecs' bulk suites (corpus at
  every lane count, 3 MB through both async forms) in release.
- Instructions: the old code can't run beside the new in one process (the change is the scheduler both encoders and
  the decoder share), so old and new were built side by side (the D6 files reverted in an APFS copy of the package)
  and run alternately, old, new, old, new, all 37 `Parallel` rows each time (`fix-D6-old-1`, `fix-D6-new-1`,
  `fix-D6-old-2`, `fix-D6-new-2`). Every row whose count is deterministic is the same in all four runs (the inflate
  rows, the 256 KB and Main.js rows, dickens' Brotli and level-1 rows); the samba rows, whose counts include the
  workers' spin-waits for a slot (`sched_yield` loops), spread as much between the two old runs as between old and new
  (DEFLATE level 6 on 10 lanes: old 2,021 M and 1,950 M, new 1,931 M and 1,991 M). Flat. (`fix-D-before` →
  `fix-D1-after` had shown −4 to −8% on those samba rows and +13.5% on one async row: `fix-D-before` ran while
  HTTPBytes' benchmarks were building, and a second after-run alone gave −0.7% for the async row. Compare spin-waiting
  rows only interleaved, on an otherwise idle machine.)

**D8: the carry region is the client's.** `BlockBufferPool` had Apple Archive's 64 KiB header limit built in
(`static carryCapacity`); now it's an instance property set by the pool's initializer, `sizing`/`sized`
(`carryCapacity:`, recorded in `BlockPoolSizing`), and every `ParallelBlockDecoder` initializer (default 0). Staging
pools have none. NativeAEA passes 64 KiB to every source a walker reads (NativeAEA/RESULTS.md). Test
`carryRegionIsTheClients` (strides with and without, a carry of the region's size landing before the next block, an
engine's pool and its staging).

**D10 (these files).** ARCHITECTURE.md: §1's HTTP row as the mapping now is (one property, deflate decided by its
bytes, concatenation the format's, one shared DEFLATE decoder); the diagram's BytesCompressionAsync box lists
`ParallelCodecs.swift`, and the synchronous box the parallel codecs; §3's pool bullet the carry parameter; §5 the
parallel codecs' schedulers (`ChunkScheduler`, `InflateScheduler`), what they share, and why they aren't the block
engine. The stage-2 note below that HTTPBytes keeps its Zstandard decoder now says it was done in stage 3. NativeZip's
`ZipDecoder.chunkSize` (unused, a lazy `static let`) is gone.

## 2026-11-24: Small inputs and making coders (fix plan C0–C5; baselines `fix-C-before` → `fix-C-after`)

M1 Max, shared with another agent's builds: instruction counts judge the rows, and cycles come from a driver reading
`proc_pid_rusage` around each case (the minimum of 12 runs, old and new builds alternated).
`Writeups/BytesCompression-Review-2026-11-23.md` §2.1–2.5.

### New rows (C0)

- `Deflate 1|6 small streams N × 64 B|1 KB|4 KB dickens: Bytes`, and `: libdeflate` beside them: pieces of dickens
  through one reused encoder (1,000, 200, and 50 pieces an iteration).
- `LZBITMAP encode small streams N × 1|4|16 KB dickens: Bytes` and `: Compression`: each piece with 64 KiB of room, as
  `aa` gives every APFS chunk; setup checks Bytes' streams are Compression's, byte for byte.
- `New coder per 64 B stream: CODER` and `Reused coder, 64 B stream: CODER` for every coder (8 encoders, 10 decoders): a
  coder made, used for one 64-byte stream, and destroyed per iteration, against one kept; the difference is what a client
  that makes a coder per stream pays (lazily made state is made on the first stream, so the rows include it).
- HTTPBytes/Benchmarks: `Body 1.6 KB JSON, encoded gzip (level 6), per message: HTTPBytes content encoder, reused`.

### Stride-typed tables (C1)

`StrideTable<Group: SIMD>` (StrideTable.swift): a table of `Group.Scalar` entries in whole groups, allocated by the
table at a 64-byte boundary, so every group is aligned for its type by construction and a fill can't start misaligned or
end inside a group (the user's note: tables typed by their stride). `fill(_:)` and `fill(_:groups:)` store a group at a
time; `clear()` and `clear(groups:)` are a typed zero fill, which LLVM makes one `memset`. It replaces `LZMAWorkspace`'s
hand-written copy of the pattern and `DeflateCompressor.clear`'s run-time alignment check (`UniqueArray<Int16>` promises 2
bytes; a `SIMD8<Int16>` store needs 16).

- **LZMA's workspace, ported first**, with its codegen checked identical: `LZMAWorkspace.reset` was the same 4-instruction
  `vector128` loop (`str q0, [x1, x9]`, `add #16`, `cmp`, `b.lt`; 1,004 stores for lc 3) and an 11-instruction body,
  before and after. Then one change to the shared fill: a pointer that steps instead of an offset, so the stores
  post-index (`str q0, [x9], #16`): 3 instructions a group, the same 1,004 stores. "LZMA small streams" −0.1 to −0.2%
  (−1.0 K instructions a stream, one per group). A new or grown model is filled the same way (it was filled a `UInt16`
  at a time: 8,032 `strh` loop iterations for lc 3).
- **DEFLATE's tables** are `StrideTable<SIMD32<Int16>>`: 64 bytes a group, cleared with two `stp` a group, 4
  instructions per 64 bytes (6 with an offset: `stp` has no register-offset form; 12 before, 16 bytes a store).
- **LZBITMAP's hash table** is the first 8,193 groups of a `StrideTable<SIMD32<UInt16>>` that holds the encoder's whole
  workspace (below).

Storage that's written before it's read (windows, staged output, DEFLATE's sequences, Brotli's commands) is a second,
smaller type in the same file, `UninitializedBuffer<Element>`: exact counts, no fills.

### DEFLATE's reset (C2)

`reset()` clears only the heads its level reads: none at level 0 (which only stores), the 2-entry buckets at level 1, and
both head tables at 2–9; 64 bytes a store. Level 0 allocates no tables, level 1 no 3-byte heads or chains. `Compressor`
moved to another level of the same container keeps its encoder (`DeflateEncoder.reset(level:)`, internal), allocating a
table when a level first needs it. Output is unchanged: a harness encoding 1,370 cases (every level, raw and gzip, one
shot through fresh and reused encoders, streamed with flushes, both parallel encoders, Brotli at five qualities) gave
identical bytes from the old and new builds, and again with `MallocPreScribble` (fresh memory filled with 0xAA).

**The 3-byte heads matter only for inputs under 512 bytes**: those parse with a minimum match of 3, the only matches the
3-byte heads find; longer inputs' minimum (from their literal count) is 4 or more. Left uncleared at levels 2–9, every
existing test passed; `DeflateLevelChangeTests` (a stream at one level, then one at another, against a fresh encoder: 5 ×
5 levels on 4 KB and 400 bytes, all 100 pairs on 64 KB in bulk) traps with the clear removed (index out of bounds, from a
stale head's distance).

### LZBITMAP's table (C3)

Positions are stored less 8 (`LZBitmapEncoding.positionBias`): Compression starts every bucket at position 8, which is
now 0, so the clear is a `memset` (the review: 12.3 K against 18.5 K cycles for the 512 KB table). A group takes its
position less the bias once, as a 16-bit value stepped with the position (`entry`), inserts each lane at `entry + k`, and
takes its candidates' base from it, so the bias cancels in every period. Byte for byte Compression's on every corpus file
and capacity (`LZBitmapEncoderTests`, `LZBitmapEncoderBulkTests`); with the bias set to 0 but the zero clear kept, the
parity tests fail (102 issues).

What it took to keep the loop's instructions:
- **The table as an allocation of its own cost 1.8% on large inputs** (one more pointer live in the group loop, and
  spills): it was the workspace's base before. It's back at offset 0 of one allocation (a `StrideTable` of the table's
  group type, the other regions after it as raw memory). Without that, even with no bias, the rows read +1.7 to +3.6%.
- **Adding the bias per insert made LLVM keep eight loop invariants**: loop strength reduction rewrote `position − 8 + k`
  as `(start − 8 + k) + i` for each k, and they spilled (+8 loads a group). `Builtin.freeze_Int64` didn't stop it
  (InstCombine drops a freeze of a value that can't be poison); `entry | k` did, but cost an `and` per insert. The stepped
  16-bit entry gives one `add #8` a group in place of the position's `add`, and immediates after it.
- **What's left**: `bfi` is destructive, so the lane-0 insert copies the stepped entry first (`mov`, +1 instruction a group
  that repeats at its period; a register move the cores eliminate at rename). The group loop (`Tools/loops … compressedChunk`)
  is 437 instructions against 438 in the main path, 70 against 69 in the copy path. (Correction, 2026-11-24: those two
  "loops" were the old `Tools/loops`' address ranges; with natural loops it is one innermost loop of 477 instructions,
  both paths sharing its header. The before/after comparison of the paths stands.)

| Rows (instructions, p50 from HDR histograms) | Before | After | Change | Cycles change |
|---|---:|---:|---:|---:|
| 100 × 1 KB dickens | 8,847,360 | 7,213,056 | −18.5% | −25.5% |
| 50 × 4 KB | 9,338,880 | 8,527,872 | −8.7% | −15.8% |
| 16 × 16 KB | 9,224,192 | 8,970,240 | −2.8% | −4.0% |
| dickens 64 KB × 16 (APFS chunks) | 34,275,328 | 34,045,952 | −0.7% | −1.3% |
| xml 64 KB × 16 | 23,085,056 | 22,904,832 | −0.8% | −1.7% |
| x-ray 8.1 MB, one stream | 275,775,488 | 275,775,488 | 0.0% | +0.2% |
| dickens 9.7 MB | 325,058,560 | 325,320,704 | +0.08% | −0.1% |
| samba 16 MB | 402,391,040 | 403,439,616 | +0.26% | −0.1% |
| xml 5.1 MB | 108,724,224 | 109,182,976 | +0.42% | −0.1% |

Every 64 KiB chunk (Disk's and `aa`'s case) is faster; single streams of megabytes pay up to 0.4% in instructions (as
much as their share of groups copied at the current period) and no cycles (−0.3 to +0.2%, the move eliminated).

### Making coders (C4)

Allocations made uninitialized, filled where they're read before they're written (now a group at a time), and left
untouched where they're written first: making a coder had zeroed megabytes it might never reach (Brotli's 4 MB window
with a one-shot encoder, which never uses it) and filled 128 K `Int16`s one at a time. Pages a stream never reaches are
now never touched.

- DEFLATE: tables filled a group at a time; sequences (400 KB), staging (616 KB), and the streaming window (288 KB)
  uninitialized. The parallel encoders' slots and window too.
- Brotli: window (4.25 MB), staging (544 KB), and commands (1 MB) uninitialized; the bucket counts, which qualities 1
  and 2 (one entry a bucket) never read, not allocated there. The buckets stay zeroed (0 is empty).
- LZBITMAP: the workspace uninitialized but its constants and scratch (the key choices' unwritten bytes are zeros the
  loop reads); the table is cleared at each call anyway.
- LZMA, LZMA2, xz: the probability model filled a group at a time.

| `New coder per 64 B stream` (instructions) | Before | After | Change | Reused coder |
|---|---:|---:|---:|---:|
| BrotliEncoder quality 1 | 816,128 | 75,072 | −90.8% | 32,352 |
| BrotliEncoder quality 5 | 873,472 | 167,168 | −80.9% | 68,160 |
| DeflateEncoder level 1 | 197,248 | 81,472 | −58.7% | 46,752 |
| DeflateEncoder level 6 | 209,536 | 102,848 | −50.9% | 56,160 |
| LZBitmapEncoder | 104,640 | 53,376 | −49.0% | 34,880 |
| LZMA2Decoder (.xz whole) | 74,880 | 12,848 | −82.8% | 2,988 |
| XZDecoder (streamed) | 76,608 | 11,088 | −85.5% | 3,810 |
| LZMADecoder (raw, streamed) | 73,856 | 35,776 | −51.6% | 29,760 |

Unchanged, and why: `LZFSEEncoder` (61 K) and `LZVNEncoder` (41 K) share a 512 KB match table that must start at zero
(an entry of 0 is out of reach) and LZFSE's literal slack must be defined (wild copies read it); `ZstdEncoder` (127 K) is
mostly hash and chain tables that start at zero (768 KB of its 1.4 MB at level 3), and its literals' slack is read too.
The decoders the other agent is changing (`BZip2Decoder` 516 K: 7.8 MB, its links must be below 2²⁰ before a block
writes them; `BrotliDecoder` 124 K; `DeflateDecoder` 50 K) and `ZstdDecoder` (23 K), `LZRAVENDecoder` (62 K) were left;
the rows measure them for whoever does.

### DEFLATE on small inputs (C2 and C4 together)

| Rows (instructions per stream) | Before | After | libdeflate | Cycles before → after |
|---|---:|---:|---:|---:|
| level 1, 64 B | 74,973 | 46,236 (−38.3%) | 42,369 | 23,517 → 16,867 (−28.3%) |
| level 1, 1 KB | 122,061 | 93,307 (−23.6%) | 87,572 | −18.2% |
| level 1, 4 KB | 248,709 | 219,873 (−11.6%) | 207,094 | −7.8% |
| level 6, 64 B | 79,364 | 54,788 (−31.0%) | 58,786 | 24,448 → 21,582 (−11.7%) |
| level 6, 1 KB | 180,552 | 156,058 (−13.6%) | 141,804 | −5.7% |
| level 6, 4 KB | 502,333 | 477,757 (−4.9%) | 383,386 | −1.8% |

Level 6 at 64 bytes now runs fewer instructions than libdeflate. Other rows: `Deflate 1 JSON (1.6 KB)` −23.3%, `Deflate
6 JSON (1.6 KB)` and gzip −12.5%, `Pipeline deflate 1 + TLS send JSON (1.6 KB)` −21.5%, the 119 KB JSON rows −1.0%;
every large row equal to the histograms' resolution (`Deflate 1 dickens` 436,207,616 both).
HTTPBytes' new row, a 1.6 KB gzip body per message: 207 K → 183 K instructions (−11.6%), still no allocations.

### Brotli quality 1 on small inputs (C5): profiled, not changed

Quality 1 on the 1.6 KB JSON is 150 K instructions against Google's 69 K (quality 5 is at parity). Time Profiler
(`Tools/profile`, inlined frames attributed): 28% building Huffman codes (`sortSymbols` 9%, `assignCanonicalCodewords`
7.5%, `reversed` 4.9%, the rest of `HuffmanCodeBuilder` 7%), 18% unaligned loads in the match finder's parse, 6%
`storeComplex`, 4% `writeCommands`, 7% inlined bounds checks (`_checkIndex` on spans and `InlineArray`s), 5% range
iteration. The code builder is libdeflate's, and costs in proportion to the alphabet (704 command symbols), not to the
symbols a 1.6 KB block uses. Google's qualities 0 and 1 are a different encoder (`compress_fragment.c`: one pass, a
fixed command code layout, `BuildAndStoreHuffmanTreeFast`), so closing the gap is a port of that path, not a tweak of
this one; nothing was changed without a measured gain to show.

### Tests

- New: `StrideTableTests` (alignment for 16- and 64-byte groups, fills of some groups, clears, growth, empty tables,
  `UninitializedBuffer`), `DeflateLevelChangeTests` (fast) and `DeflateEncoderBulkTests.levelChangesEncodeAsAFreshEncoder`.
- The default set (363 tests in 65 suites) passes; the encoder suites also with `MallocPreScribble=1 MallocScribble=1`.
- Bulk, release (`BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`): `LZBitmapEncoderBulkTests` (the corpus as
  64 KiB chunks and whole, capacities), `DeflateEncoderBulkTests`, `LZCompressionParityBulkTests`, `LZEncoderBulkTests`,
  `LZMABulkTests`, `LZMAStreamingBulkTests`, `ParallelDeflateBulkTests`, `PipelineBulkTests`: 28 tests in 8 suites pass.
- The zero-allocation gates (`thresholds check --filter 'Allocations:(Deflate|Brotli|LZBITMAP|LZFSE|LZVN|Zstd|Decompressor|LZMA|Pipeline).*'`)
  are still at zero.
- Disk's suite (72 tests) passes; Disk's compressed-extraction rows moved within their noise (kernel time in the
  instruction counts: the codec-free "plain" rows moved −1.7% and −2.6%).

## 2026-11-24: Honest units, and headers read a part at a time (fix plan A3 and B9; baselines `a3-before` → `a3-after`)

M1 Max, shared with another agent's builds: instruction counts, not times, judge the rows.
`Writeups/BytesCompression-Review-2026-11-23.md` §1.3 and §3.1.

### What was wrong

`ByteTransform.maximumUnitByteCount` is the most unconsumed input a call may need before it can make progress; `Pipeline`
sizes its buffer by it and traps when a stage holds more. bzip2 and Brotli declared 1 (the default) and held a block's
tables or a meta-block's header back until all of it had arrived, reading it again from its start on every call:
- a `Pipeline` with 256-byte buffers trapped on a valid 49 KB bzip2 stream, and on Brotli's `-q 11` output of mozilla,
  x-ray, dickens, and samba with 1 or 2 KB ones (x-ray's first 2 MB held 4,852 bytes back here; the whole file, 7,780);
- a corrupt bzip2 stream's code lengths could step `+1 −1` without end, so what it held had no bound at all;
- input arriving a little at a time cost the square of a header's size: a crafted 189 KB Brotli header in 97-byte steps
  took 2.69 s, a byte at a time about 97 times that.

DEFLATE declared 1 too, holding up to a dynamic block's header (its docs said 512 bytes).

### The fix: each header in parts, each part whole

**bzip2** (`BZip2Stream.readTableHeader`, `readTableBody`, a `.tables` streaming stage with `BZip2TableProgress`): the
block's header and symbol map through the selector count are one part (395 bits at most, read again from the block's
magic as before); then the selectors 256 at a time; then each table's code lengths, its decoding tables built when they're
read. A part that runs past the input's end is left for the next call; the parts before it stay read (selectors, lengths,
and built tables are in the workspace already). A code length now takes at most 20 steps of ±1 from the last
(`maximumLengthSteps`: lengths are 1 through 20, so 19 reach any; libbzip2 writes the fewest): the 21st is
`invalidValue`. That bounds the largest part, one table's lengths, at 5 + 258 × 41 = 10,583 bits, so
`BZip2Decoder.maximumUnitByteCount` is 1,324 bytes (the part from any bit of its first byte). The whole-buffer decoder runs
the same two functions (an incomplete body is `insufficientData`), so both paths refuse the same streams.

**A deliberate difference from libbzip2**, which accepts any number of steps: a real stream with 12 `+1 −1` pairs added to
its first code length decodes there, to the same bytes (the CRCs cover the data, not the bits), and is `invalidValue`
here (`StreamingUnitTests.libbzip2TakesStepsTheBoundRefuses`). No encoder writes such pairs.

**Brotli** (`BrotliStream.readCompressedHeader`): a compressed meta-block's header is read a part at a time (`HeaderPart`):
each category's block types (its count, block-type and block-count codes, and first count), the distance parameters with
the context modes and the literal map's code, every context map entry one at a time, each map's move-to-front bit, and
every literal, command, and distance tree. The stream keeps the part it's at, the tree counts, and the map's code and next
entry; a part that runs past the end drops the tables it built (`BrotliPrefixCodes.mark` / `removeAll(after:)`) and is read
again on the next call. The largest part is a command tree's prefix code: 2 + 18 × 4 + 5 × 704 = 3,594 bits (a complex
code's HSKIP and code-length code, then at most 5 bits a symbol: a repeat code's 7 or 8 bits cover at least 3), so
`BrotliDecoder.maximumUnitByteCount` is 451 bytes. A crafted header with 256 block types and trees of every kind, full
context maps, and every symbol's length in 5 bits (each command code 2 bits short of the worst case; 189 KB in all) held
back 449. Resumable parsing was not invasive: the header's
code was already a sequence of reads into the stream's own state; it became a loop over parts with a commit after each.

**DEFLATE** declares 289 bytes: a dynamic block's header (3 + 14 + 19 × 3 + 318 × 7 = 2,300 bits, read whole as before).
gzip's names, comments, and extra field are taken as they arrive; Zstandard keeps partial units itself (1); LZMA 20; xz
65,542.

**Per format:** `DecompressionFormat.maximumUnitByteCount` (`Int?`, `nil` for the whole-buffer formats), and
`Decompressor.maximumUnitByteCount` the largest of them (xz's). `ChunkedDecompressor.stagingCapacity` became
`stagingCapacity(for:)`: twice the format's unit and at least 256 KB, which is every format's (`start` grows the buffer
for a format that needs more; none does now). NativeZip's `StagedInputTests` takes the size from it. HTTPBytes' carry
buffer was 132 KiB "for Zstandard's largest block" (Zstandard holds back nothing); it's now twice the largest unit of its
codings, Brotli's: 902 bytes.

### Measured

The most input held back fed a byte at a time (`StreamingUnitBulkTests`: each Silesia file's first 2 MB; zlib at 9,
Brotli at 11, zstd at 3, bzip2 at 9, xz at 6), against each unit:

| Format (unit) | dickens | mozilla | x-ray | samba | xml | ooffice |
|---|---:|---:|---:|---:|---:|---:|
| DEFLATE (289) | 81 | 124 | 87 | 91 | 78 | 125 |
| Brotli (451) | 102 | 151 | 79 | 105 | 119 | 151 |
| Zstandard (1) | 0 | 0 | 0 | 0 | 0 | 0 |
| bzip2 (1,324) | 81 | 99 | 97 | 82 | 75 | 97 |
| xz (65,542) | 61,445 | 61,444 | 61,445 | 61,446 | 61,447 | 61,445 |

Input in small steps (release; "before" is the new code with each header restarted from its start on every call, as the
old code did):

| Stream, step | held back before | held back after | time before | time after |
|---|---:|---:|---:|---:|
| x-ray `.br` (`-q 11`), first 2 MB, 1 byte | 4,852 | 81 | 0.64 s | 0.16 s |
| x-ray `.br`, first 2 MB, 64 KiB | 3 | 3 | 27 ms | 24 ms |
| crafted Brotli header, 189 KB, 97 bytes | 189,148 | 449 | 2.69 s | 6.9 ms |
| crafted Brotli header, 1 byte | | 449 | (not run: about 4 min) | 0.38 s |
| bzip2's largest tables (32,767 selectors, 6 × 258 lengths of 20 steps; 32.5 KB), 97 bytes | 32,442 | 1,314 | 14.9 ms | 0.5 ms |
| the same, 1 byte | | 1,323 | | 32 ms |

Decode rows (exact p50s read from the unslimmed baselines' histograms: `bench-table`'s 3 digits turn a 100-instruction
change on a 1.6 KB row into +1.5% or +1.8%): every decode row on a whole file or 119 KB within ±0.15% (minimums within
±0.04%); encode rows (untouched) within ±0.2% but three parallel samba rows (−1.0 to +0.4%, their usual spread); mallocs
0 on every `Allocations:` row, before and after. The small streams pay the parts' bookkeeping (a store of the part and
position per part, a commit per map entry), a few hundred instructions a stream:

| Row (instructions, p50; minimum) | before | after | |
|---|---:|---:|---:|
| Brotli decode q11 JSON (1.6 KB): whole | 67,328; 67,381 | 67,584; 67,517 | +0.38%; +0.20% |
| Brotli decode q11 JSON (1.6 KB): streaming 64 KB | 67,712; 67,741 | 68,032; 68,025 | +0.47%; +0.42% |
| Brotli decode q5 JSON (1.6 KB): whole / streaming | 55,040 / 55,424 | 55,136 / 55,520 | +0.17% / +0.17% |
| BZip2 decode -9 JSON (1.6 KB): whole / streaming | 84,224 / 86,208 | 84,416 / 86,272 | +0.23% / +0.07% |
| BZip2 decode -9 mozilla (48.8 MB): whole / streaming | 3,101.7 / 3,110.1 M | 3,105.9 / 3,112.2 M | +0.14% / +0.07% |
| Brotli decode q11 x-ray (8.1 MB): whole / streaming | 456.4 / 471.1 M | 456.4 / 471.1 M | 0.0% / 0.0% |

### Tests

`StreamingUnitTests` (fast): the declared units; every streaming format fed a byte at a time holds back less than its
unit; `Pipeline`s with 256-byte buffers decode a 180 KB block of bzip2, a `-q 11` Brotli stream, and the crafted header;
the crafted header decodes the same in Google's decoder and this one; 20 steps per length read, 21 refused (whole and a
byte at a time); a stream stepping `+1 −1` for 100 KB throws `invalidValue` whole, a byte at a time, and through a
`Pipeline` (which it trapped); the libbzip2 difference above; bzip2's largest tables in 97-byte steps.
`StreamingUnitBulkTests`: the corpus table above, the corpus through 256-byte `Pipeline`s (Brotli, bzip2, DEFLATE), and the
largest headers a byte at a time within 20 s each (0.4 s together). HTTPBytes: `ContentCodingPieceTests.aByteAtATime`
(pieces of one byte, each passed once, through the 902-byte carry, for gzip, br, deflate, zstd, and gzip + br).

Each fix broken once: Brotli's parts restarted from the header's start every call (the old behavior) failed
`craftedBrotliHeaderDecodes` (held 189 KB; 58 s in debug against 0.6 s) and trapped `smallPipelineBuffersDecode`; bzip2's
tables restarted the same way failed `largestBZip2TablesInSteps`; the step bound removed failed
`codeLengthStepsAreBounded` and `endlessCodeLengthStepsThrow` (its `Pipeline` trapped).

## 2026-11-24 (fix plan, phases A and B): where a stream ends, parallel inflate's budget, Zstandard's window and one-shot, Compressor's parameters

The fixes for `Writeups/BytesCompression-Review-2026-11-23.md` (reproducers in `~/Scratch/compression-review-2026-11-23/`). Each
fix's test was run against the code with the fix disabled and failed, as noted.

**A stream's end with input still to come (plan A2, review §1.1).** For the formats that concatenate (gzip members,
Zstandard frames, xz and bzip2 streams), a stream's end isn't the data's end while more input may follow. gzip,
Zstandard, and xz report `.finished` only with all their input consumed; bzip2 also with 1–3 bytes left (too few to
tell whether `BZh` follows), and with four or more that aren't a header (its real end). Two places took such an end as
final:
- `ChunkedDecompressor` with staged input: a piece ending exactly at a stream's end ended the data. Half of two
  streams came out, `finished`, no error; a ZipCrypto zstd entry whose first frame filled the 256 KB staging buffer
  exactly was refused as a size mismatch (frames a byte shorter or longer decoded). Now it tracks whether the input
  has ended (`fillInput` adding nothing, or `endInput()`); at a tentative end it returns `.needsInput` with the chunk
  open and continues the decoder into what's added, and once the input has ended it finishes or throws
  `insufficientData`, never asking again. `fillInput` throws `insufficientCapacity` when the staged bytes fill the
  buffer (0 there would have read as the input's end). The rule is one function,
  `DecompressionFormat.endIsFinal(unconsumed:inputEnded:)`, with `allowsConcatenation`.
- `BZip2Decoder.transform` (every `Pipeline` with bzip2 in it): 1–3 bytes left after an end were reported as the end
  (two streams cut 1–3 bytes past the first: 400,001 of 666,670 bytes, `finished`). Now `.needsInput` unless flushing.

Tests: `StreamEndTests` (each concatenating format, staged and through `transform`, cut exactly at the first stream's
end and 1–4 bytes past it; one stream; cut short; trailing bytes, which bzip2 leaves and the others refuse, pinned) and
`StreamEndBulkTests` (every cut point of three streams per format); NativeZip's `StagedInputTests` (two zstd frames in a
ZipCrypto entry, the first `stagingCapacity` − 1, exactly, + 1 bytes). With `endIsFinal` always true: 15 cases failed,
and the ZIP test failed at exactly the staging size with the review's error.

**Parallel inflate's segments within the output's room (plan B4, review §1.9).** Segments decode from guessed split
points into buffers of their own, which grew with whatever a segment decoded: 4 MB of flushed zeros into 16 MiB of
output reached 10 GB before the join found it too small. Now a call has a budget of decoded bytes equal to the output's
room (an atomic); a segment pays for what it decoded before each growth and grows by at most what's left. With nothing
left it stops, failed, and the join decodes its region again in place, which fits or throws `insufficientCapacity` as a
sequential decode would. A valid stream into an output of exactly its size decodes as before at every lane count (the
existing sweeps use exact capacities). Test `segmentsStayWithinTheOutputsRoom` (64 MiB of zeros, a full flush every
MiB, into 1 MiB at 2, 8, 16 lanes: the segments' buffers stay under 8 MiB; with room, it decodes); with the budget
unlimited it failed at every lane count. The budget is touched only when a segment grows (the cold path).

**Zstandard's window (plan B5, review §1.10).** A frame that doesn't state its content size takes its window from a
6-byte header, up to the decoder's limit (128 MiB by default; 8 MiB under HTTP), and streaming reserved it zero-filled:
every page resident before a byte decoded, and every ZIP worker decoding a zstd entry could hold 128 MiB.
- The window is reserved unzeroed. A frame reads only window bytes it has written (offsets are checked against its
  history), and the window was already reused across frames without zeroing.
- `DecompressionFormat.zstd(maximumWindowSize:sizeHint:)` (`ZstdDecoder.reset(sizeHint:)`) bounds every frame's window
  by the container's size, as `.xz(sizeHint:)` does; ZIP's method 93 passes the entry's size. The hint lowers the
  window that matches may use, not only the memory: the decoder wraps its window at its size, so a smaller buffer
  with the frame's full window would have let a stream decoding past its hint copy overwritten history. Matches past
  the window are refused (the careful path checks offsets against it; the fast path copies only from the contiguous
  segment being written), so a stream decoding to more than its hint decodes right or throws, never wrong bytes.
- The hint isn't part of `Decompressor`'s decoder-reuse comparison: one decoder serves every entry.
- Test `sizeHintBoundsTheWindow`: the 6-byte-header frame with one 1,000-byte block reserves under 130 KB with the hint
  and 128 MiB without; a stream with matches 20 KB back decoded with a 10 KB hint decodes right or throws.
  (`startFrame` already limited the window to a stated content size: a test of that shape would have passed before.)

**Compressor's parameters (plan B7, review §1.12).** `Compressor.reset(for:)` didn't throw; a Zstandard window out of
10–27 trapped (`ZstdEncoder.Parameters`' precondition) while every other parameter was clamped silently, and Zstandard's
level 0 ran as level 1 (libzstd's 0 is its default, 3). Now `reset(for:)` throws `invalidValue` for what no encoder
takes (negative levels and qualities; Brotli's window out of 10–24, Zstandard's out of 10–27) and leaves the format as
it was; high levels still run as each encoder's highest, which `CompressionFormat`'s documentation now says (Brotli
10–11 as 9, Zstandard above 4 as 4, DEFLATE above 9 as 9, 0 stored); level 0 is 3. `Compressor` is a
`ResettableByteTransform`, so a `Pipeline` can choose its encoder at run time as it can its decoder. HTTPBytes'
`HTTPContentEncoder(_:level:)` throws `unsupportedCoding` for a negative level; Disk's fixed formats can't fail. Tests:
`CompressorTests` (each refused parameter, the format unchanged; levels as documented, byte for byte; a `Compressor`
and a `Decompressor` as `Pipeline` stages with 4 KB buffers).

**Instructions (`move-after` → `fix-B-bc-after`, the 181 decode rows both have: every Zstandard, inflate, and parallel
inflate row).** Flat: none moved more than 1% but one parallel async row (−1.1%, within its spread between runs).

**Zstandard's one-shot (plan B8).** `ZstdDecoder.decompress(_:maximumSize:)` had no callers outside the tests and
defaulted to an unbounded size, so 1 MB of input could make a zeroed 32 GiB array from its header's claim: it's
`package` now, `maximumSize` is required, and a claim sizes the first array only up to 1 MiB (the rest grows as decoded).

## 2026-11-23 (stage 3): LZMA's model reset by groups, Zstandard's window limit in the format, false sizes refused (baselines `stage3-before` → `stage3-after`)

M1 Max, macOS 27.2, Xcode 27.3; NativeZip's and HTTPBytes' baselines of the same names ran beside these (instruction
counts, not times). New rows, added (benchmark code only) before `stage3-before`: **LZMA small streams** (1,000 pieces of
4 KB of dickens, each its own raw LZMA or xz stream at liblzma's preset 6, through `Decompressor`, whole or streamed: what
a ZIP of small LZMA or xz entries costs, a model reset per stream).

### LZMA's probability reset, a 16-byte group per store

`LZMALoop.resetState` filled the model with `update(repeating: 0x400, count:)` on a `UInt16` pointer: one `strh` per
probability, a 4-instruction loop over 8,032 of them for lc 3 (about 32 K instructions), at every stream's start and every
LZMA2 state reset. `LZMAWorkspace` is now sized and reset by its store stride: its memory is whole groups of eight
probabilities (`SIMD8<UInt16>`, 16 bytes; every model's count is a multiple of 8), allocated by the workspace itself at a
64-byte boundary, so each group is aligned by construction rather than by a run-time check (`DeflateCompressor.clear`'s
form); `reset(_:)` checks the model fits (a `precondition`, so the callers lost their `unsafe`) and stores a group at a time.
`Tools/loops`: `LZMAWorkspace.reset(_:)` is one 4-instruction `vector128` loop around `str q0, [x1, x9]` (1,004 stores for
lc 3); inlined into the xz and whole-buffer decoders, called once per stream from `LZMADecoder.reset`. The memory stays
bound to `UInt16` (what the decoder reads and adapts); the group stores are raw stores, which memory of any trivial type takes.

| Row (instructions) | before | after | |
|---|---:|---:|---:|
| LZMA small streams raw -6, 1,000 × 4 KB: whole / streamed | 668 / 679 M | 640 / 651 M | −4.2% / −4.1% |
| LZMA small streams xz -6, 1,000 × 4 KB: whole / streamed | 670 / 672 M | 642 / 643 M | −4.2% / −4.3% |
| NativeZip: Inflate + CRC 2,000 small files: LZMA / xz (4–16 KB entries) | 1,423 / 1,427 M | 1,366 / 1,370 M | −4.0% / −4.0% |
| LZMA decode, LZMA stream, Decompressor rows on whole Silesia files (one reset each) | | | 0.0 to ±0.1% |

About 28 K instructions per stream, as counted. Mallocs: every `Allocations:` row 0. (What the rest of a 4 KB stream costs,
about 640 K instructions, is its decoding: small streams code more literals, about 150 instructions a byte against 42 for a
whole file.)

### Zstandard: `.zstd(maximumWindowSize:)`, and HTTPBytes on `Decompressor`

`DecompressionFormat.zstd` takes the window limit (`case zstd(maximumWindowSize: Int = ZstdDecoder.defaultMaximumWindowSize)`):
a frame needing more is refused (`insufficientCapacity`) before anything is allocated, as `ZstdDecoder(maximumWindowSize:)`
does. Other clients' default is unchanged (128 MB); they now write `.zstd()` (ZIP's method 93 mapping, the tests; patterns
`case .zstd:` are as before). `Decompressor` keeps its Zstandard decoder while the limit stays the same and makes a new one
when it changes. HTTPBytes' content decoder dropped its own `ZstdDecoder?` and resets its `Decompressor` for
`.zstd(maximumWindowSize: 8 << 20)` (RFC 9659): ARCHITECTURE.md §5's last codec layer outside this package is gone. Its
rows: below (HTTPBytes/RESULTS.md); new test `DecompressorTests.zstdWindowLimit` (refused at 8 MB, decoded at the default, the
decoder remade when the limit changes, a negative limit `invalidValue`).

### A content size the input can't hold

`ZstdDecoder.decompress(_:maximumSize:)` (the array-returning convenience) made its array from the frame header's content
size, limited only by `maximumSize`, whose default is `.max`: a 14-byte frame claiming 2^62 bytes aborted the process in
`malloc` ("failed to allocate 4611686018427387936 bytes", confirmed by the new test with the check disabled), and a large
allocatable claim was zero-filled before a block was read. A block decodes to at most 128 KiB and takes at least 4 bytes
(an RLE block), so no stream decodes to more than 32,768 times its size: a larger claim is refused as `invalidValue` before
allocating. Test: `ZstdDecoderTests.convenienceRefusesSizesTheInputCantHold` (the false frame; a 1 MB RLE frame still
decodes). Found by the input-conversion sweep (below).

### The input-conversion sweep: BytesCompression's parsers

Every checked conversion and checked arithmetic on input-derived values in the decoders and container code was read
(a review agent, then each finding checked here). No reachable trap of the `Int(x)`/`+` kind: sizes are bounded where
they're read (XZ's varints `<= Int.max` before `Int(_:)`, pbz blocks at 256 MiB, LZMA headers' sizes, Zstandard's window
and block sizes) and the hot paths' arithmetic is wrapping with checks before use. What the sweep did find:

| Finding | Verdict |
|---|---|
| `ZstdDecoder.decompress(_:maximumSize:)`: an array of the header's content size | **fixed** (above) |
| `ParallelDeflateDecoder`: each segment's buffer doubles on `.outputFull` with no limit (the output's capacity is checked only in the join); a bomb split by sync flushes grows every segment to its whole decoded region | memory, not a trap; not fixed (only BytesProbe uses the parallel decoder): pass the output's free capacity into the segments |
| Streaming Zstandard reserves its window zeroed (`GrowableWorkspace.reserve`): a 6-byte header makes 128 MiB resident (8 MiB under HTTP's limit) | bounded by `maximumWindowSize`; not changed |
| `Decompressor`'s `decodedSize`, `sizeHint`, `uncompressedSize` from containers (NativeZip passes `entry.uncompressedSize`, now below 2^62) | checked against the output's capacity before use, or used only in `min`/wrapping arithmetic: safe at any value |

## 2026-11-23 (later): NativeZip's and NativeAEA's codec layers moved here and unified (baselines `unify-before` → `unify-after`)

Stage 2: the compression and decompression above the codecs, which NativeZip, NativeAEA, Disk, and HTTPBytes each had
their own of, is here once. The design (what's unified, the interfaces, what stayed where and why) is
[ARCHITECTURE.md](ARCHITECTURE.md). No codec changed; no algorithm changed.

### What moved, what's new, what went

| Was | Now | |
|---|---|---|
| NativeAEA `Buffers.swift` (`SegmentBufferPool`) | `BytesCompressionAsync/BlockBufferPool.swift` (`BlockBufferPool`), `git mv` | the same code, inlinable with `@usableFromInline` state (BytesAsync's pattern) |
| NativeAEA `BlockStream.swift` and `SegmentStream.swift`'s engine (`ChunkSource`, `DecodedChunk`, `ChunkCounters`, slots, decoder tasks, producers, `UpstreamReader`) | `BytesCompressionAsync/ParallelBlockDecoder.swift`, `git mv` of BlockStream.swift: `ParallelBlockDecoder<Stage>`, `OrderedBlockSource<Failure>`, `DecodedBlock`, `BlockJob`, `BlockContext`, `BlockStage`, `BlockDecodingError`, `BlockDecodingFailure`, `BlockDecodingCounters`, `UpstreamBlocks` | two engines → one: indexed blocks (atomic claims), `pbz` from a file or an upstream source (producer + queue), plain slices; one ring of slots for both (segments had a slot per segment) |
| NativeAEA `SegmentCodec` (codec per segment, size check) | `BlockContext.decompress` (engine) and `DecompressionFormat(aeaSegment:)`/`(pbzBlock:)` | `SegmentCodec.swift` → `SegmentChecks.swift` (MAC, checksum, Murmur64 stay) |
| NativeAEA `PBZ` (pbz framing), `PBZHeader`/`PBZBlockHeader` records, `AEACompression` | `PBZ.swift` (`PBZ`, `PBZError`), `AppleArchiveCompression` in `ContainerFormats.swift` | `AEARootHeader.compression` and `AppleArchiveFile.compression` are `AppleArchiveCompression` now |
| NativeZip `ZipDecoder`'s buffers, modes (whole, history, stream), and stepping | `ChunkedDecompressor.swift` (`ChunkedDecompressor`): borrowed or staged input, `.needsInput` resumes the same chunk | `ZipDecoder` keeps decryption (filling the staged input), the method mapping call, the LZMA end-marker limit, `ZipError`; −151 lines |
| NativeZip's method `switch` and LZMA header parse | `DecompressionFormat(zipMethod:uncompressedSize:)`, `LZMAProperties(zipHeader:)`, `.zipLZMA(_:uncompressedSize:hasEndMarker:)` | `ZipArchive.Method.isSupported` asks the mapping |
| Disk `ChunkEncoders`' four encoders, `ForkUnpacker`'s three decoders | `Compressor` (new, `Compressor.swift`: `CompressionFormat`), `Decompressor` | `DiskCodec.compressionFormat`/`.decompressionFormat`; `StoragePolicy`, the fork layout, raw markers stay in Disk |
| HTTPBytes `HTTPContentEncoder`'s three encoders | `Compressor` | |
| NativeAEA XIP's TOC (zlib) and Metadata (bzip2) one-shot decoders | `Decompressor` | |

Lines: NativeAEA's library 5,151 → 4,278 (−873), NativeZip 3,344 → 3,195 (−149), HTTPPayload −8, Disk +4; this
package +1,657 (the engine and pool, 1,042 with their documentation, were 1,138 lines in NativeAEA as two engines; the
rest is new: mappings 107, `PBZ` 76, `Compressor` 140, `ChunkedDecompressor` 292). Tests: `BlockDecoderTests` (10
tests: the mappings, framing, `Compressor` byte for byte against each encoder, staged against borrowed input in each
mode, the engine indexed, framed from a file and from upstream, slices, failures, cancellation, and the pool's
activation test, moved from NativeAEA).

Errors stay typed and composed: the engine's are `BlockDecodingError`; NativeAEA's `AEAError` conforms to
`BlockDecodingFailure` (`.decoding(e, block)` → `.decompressionFailed(segment:, BytesError)`, which carried a `String`
before; framing → `.invalidArchive` with the old messages; `.cancelled`). NativeZip maps `BytesError` as before.

### Instructions and mallocs before and after

M1 Max, macOS 27.2, Xcode 27.3; each run one package after another (`unify-before` before the first edit), no other
benchmark beside them (a release build of NativeZip ran beside part of the `unify-after` run: instruction counts, not
times). Single-threaded rows (decoding and encoding):

| Row | before | after |
|---|---:|---:|
| NativeZip: Inflate + CRC 32 MB text: Bytes / Deflate64 | 147 M / 148 M | 147 M / 148 M |
| NativeZip: Inflate + CRC 32 MB text: bzip2 / LZMA / xz | 1,534 / 1,412 / 1,427 M | 1,534 / 1,412 / 1,427 M |
| NativeZip: Inflate + CRC 32 MB text: ZipCrypto / AES-256 (staged input) | 241 / 181 M | 241 / 181 M |
| NativeZip: Decrypt + CRC 32 MB text: ZipCrypto, stored | 493 M, 1 malloc | 492 M, 0 mallocs |
| NativeZip: Inflate + CRC 2,000 small files: Bytes (whole mode) | 162 M | 161 M |
| NativeZip: Inflate + CRC 32 MB raster; Zstd + CRC text, raster; Stored + CRC | 116; 377, 139; 29 M | equal |
| BytesCompression: Decompressor xz -6 dickens (0 mallocs every format) | 649 M | 649 M |
| HTTPBytes: Body rows, decode (gzip whole, chunked, one stage; br) | 4.735, 4.887, 4.891, 23 M | equal |
| HTTPBytes: Body rows, encode through `Compressor` (gzip 6, br 5, zstd 3) | 138, 182, 26 M | equal (0 mallocs) |
| NativeAEA: Decode segment 0 (the benchmark's own decoder, unchanged) | 1,191 M | 1,190 M |

Every single-threaded row is equal to `bench-table`'s three digits, but two that went down: "Inflate + CRC 2,000 small
files" (−0.6% at three digits, 162 → 161 M: each small entry now goes through `ChunkedDecompressor`'s whole mode) and
the stored ZipCrypto row (−0.2%, and one malloc fewer:
the staged input is made on the first *compressed* encrypted entry now, so a stored one no longer allocates 256 KB it
never uses). Mallocs are unchanged on every other row, and every zero-malloc gate passes (HTTPBytes' three,
`Allocations:Decompressor_every_format`).

Parallel and file-system rows (whole processes, kernel included):

| Row | before | after |
|---|---:|---:|
| NativeAEA: List (decode, verify, parse) synthetic | 272 G, 31,000 mallocs | 272 G, 31,000 |
| NativeAEA: Extract synthetic: archived / lzfse / none / archived + progress | 413 / 546 / 303 / 413 G | 413 / 545 / 303 / 413 G |
| NativeAEA: Extract mallocs (archived / lzfse / none) | 452 / 457 / 347 | 434 / 442 / 368 (earlier runs: 476–486, 378) |
| NativeZip: Verify 2,000 small files (parallel) | 192 M, 137 mallocs | 191 M, 137 |
| NativeZip: Extract 32 MB text: bzip2 / LZMA / xz / Zstd / Deflate64 | 1,566 / 1,443 / 1,456 / 411 / 181 M | 1,567 / 1,444 / 1,461 / 410 / 181 M |
| NativeZip: Extract 2,000 small files (1–8 workers, progress) | 2,770–2,867 M | 2,747–2,930 M (±5%, kernel) |
| NativeZip: Extract 20,000 small files (3 forms); 8 archives of 64 MB | 23, 23, 27 G; 2,907 M | equal; 2,923 M |
| Disk: Compressed 2,000 x 1–64 KB (LZBITMAP, LZFSE, LZVN, zlib inline) through `Compressor` | 5,075 / 7,504 / 7,520 / 8,623 M | 4,987 / 7,420 / 7,462 / 8,582 M |
| Disk: Xcode-like 5,000 files LZBITMAP / LZVN; Large file 1 GB LZBITMAP | 28 / 53 G; 38 G | equal |

The extraction rows move with the kernel's work as they always have (the uncompressed "plain" control −2.9%, the 2,000
small files rows ±5% in both directions); the decoding inside them is the single-threaded rows'. NativeAEA's extraction
mallocs (task allocator slabs, writers' scratch) vary by run as before.

**Codegen.** The engine is generic over its stage and inlinable, so NativeAEA specializes it: `Tools/calls --target
NativeAEA NativeAEA 'ParallelBlockDecoder|AEASegmentStage|…' --callee 'swift_getGenericMetadata|swift_allocObject|witness'`
shows only `specialized ParallelBlockDecoder.*` functions, no generic metadata calls, no allocation in the decode loop
(`decodeTask`, `decode`, the producers: only the per-call `RawStorage` header buffer, as before), and the stage's
`decode` called as `specialized BlockStage.decode`. NativeZip's decoder calls `ChunkedDecompressor.nextChunk(into:)`
once per chunk and `start`/`borrowInput`/`stageInput` once per entry (they were calls into `Decompressor` before).

### Found

- **The upstream source of a framed engine isn't run by it**: whoever builds a `pbz` stream over another source runs
  both (NativeAEA's `AEAPayload.run()` does). The new engine test hung until it did; documented on `Input.upstream`.
- **HTTPBytes' Zstandard decoder stays its own**: `Decompressor`'s `.zstd` has no window limit, and HTTP needs RFC 9659's
  8 MB one (`ZstdDecoder(maximumWindowSize:)`). A `.zstd(maximumWindowSize:)` format would unify it (deferred: it
  changes every `.zstd` client). (Done in stage 3: `.zstd(maximumWindowSize:)`, and HTTPBytes decodes through
  `Decompressor`.)

## 2026-11-23: the move out of Bytes (baselines `move-before` → `move-after`)

Stage 1 of a larger plan (NativeZip's and NativeAEA's codec layers come here next): the `BytesCompression` module moved
to this package unchanged, so `import BytesCompression` works everywhere. No behavior and no code changed beyond what
the move needed.

### What moved (with `git mv`, so history follows)

| From (Bytes) | To (here) |
|---|---|
| `Sources/BytesCompression` | `Sources/BytesCompression` (two imports: `CBytesCRC` → `CBytesCompression`; comments naming BytesAsync's entry points) |
| `Sources/BytesAsync/ParallelCodecs.swift` | `Sources/BytesCompressionAsync/ParallelCodecs.swift`, a module of its own (adds `internal import BytesAsync`) |
| `Sources/BytesReferenceCodecs`, `CLibDeflate`, `CBrotli`, `CZstd`, `CLZMA`, `CBZip2` | `Sources/…` (nothing in Bytes used them) |
| `Tests/BytesCompressionTests` | `Tests/BytesCompressionTests` (adds `import BytesCompressionAsync` to the two parallel suites) |
| `Tests/BytesCryptoTests/PipelineTests.swift` (the tests through codecs) | `Tests/BytesCompressionTests/PipelineTests.swift`; the four codec-free tests stayed in Bytes, in a new file of the same name |
| the codec tests of `Tests/BytesAsyncTests/AsyncTests.swift`, `ConcurrentTransformTests.swift` | `Tests/BytesCompressionTests/AsyncTests.swift`, `ConcurrentTransformTests.swift` (same suite names) |
| `Benchmarks/CompressionBenchmarks` (target name kept, BytesCrypto's rows included) | `Benchmarks/CompressionBenchmarks` |
| `.benchmarkBaselines/CompressionBenchmarks`, `Thresholds/CompressionBenchmarks.*` (52) | `.benchmarkBaselines/CompressionBenchmarks`, `Thresholds/` |
| `Benchmarks/RESULTS-{zstd-encoder,bzip2,lz4-lzfse,lzbitmap,lzraven}.md`, `LZRAVEN-FORMAT.md` | `Benchmarks/` (links fixed) |
| the CompressionBenchmarks part of `Benchmarks/portable-subset.txt`; `bench` | `Benchmarks/portable-subset.txt`; `bench` (the same script) |

### The package

- Products: `BytesCompression`, `BytesCompressionAsync` (the parallel codecs' `async` entry points), `BytesReferenceCodecs`
  (test and benchmark support, used by NativeZip's tests and benchmarks, NativeAEA's and HTTPBytes' benchmarks).
- Targets: `CBytesCompression` (C: `bytes_crc_fold`, the one wrapper BytesCompression called from Bytes' `CBytesCRC`,
  copied with its name; Bytes keeps its own for CRC-32 and Adler-32), `BytesCompression`, `BytesCompressionAsync`,
  `BytesReferenceCodecs`, the five system libraries, `BytesCompressionTests`, `CompressionBenchmarks`. Settings as in
  Bytes (`commonSettings`, `strictSettings`, `portableSwiftSettings`, `BuiltinModule` for BytesCompression).
- Traits: Bytes' four (`NEONShuffle`, `HardwareCRC`, `HardwareCrypto`, `Portable`; default the first three), each passed
  on to Bytes under the same condition, so `--traits Portable` and `--disable-default-traits` build Bytes the same way.
  `./bench optimized|portable|portable-no-c` as in Bytes.

### Dependency changes

- Bytes no longer has BytesCompression, BytesReferenceCodecs, or the reference libraries; `BytesAsync` depends only on
  `Bytes`. SwiftPM forbids package cycles, so what BytesCompression used from Bytes at `package` access became public:
  `likely(_:)` and `unlikely(_:)` (Builtins.swift, `@_transparent`), and BytesAsync's `perform(on:_:)` (now
  `@inlinable public`, with `public import Dispatch` in Offloading.swift).
- Disk, NativeZipArchive, NativeAEA, HTTPBytes, HTTPBytes/Benchmarks, SocketStream, and Tools/probes/BytesProbe depend
  on `../BytesCompression` for `BytesCompression` (and `BytesReferenceCodecs`); the Nunarchiver project lists the local
  package (no product: the app links none of its own).

### Instructions before and after

`move-before` was saved in Bytes before any edit, `move-after` here; the dependents' rows in their own packages. Both
runs had other benchmark runs beside them (instruction counts, not times).

**The machine code is identical.** Every object file of `BytesCompression` (49), `Bytes` (34), `BytesCrypto` (17),
`BytesBase64`, and of the dependents measured (`Disk` 18, `NativeZip` 12, `HTTPPayload` 4) disassembles identically
before and after (`objdump -d -r` of the release objects, old ones from the committed tree). `CompressionBenchmarks`
differs only in `ParallelBenchmarks.o` (the async entry points' new module). What did change:

- `BytesAsync`: `perform(on:_:)`, now public, is reached through the GOT in `offloaded(to:)` (one load), and a few
  helper thunks moved between its object files.
- `ParallelCodecs.o` (BytesAsync → BytesCompressionAsync): 1,803 → 1,797 instructions; the same functions, with two
  closures of the per-call glue inlined into their partial applies. Once per call, outside the workers.

So the differences in the tables are measurement: HDR buckets and run-to-run variation, the same as in the unchanged
C references beside them.

CompressionBenchmarks, 926 rows (rows by kind and size; how many changed by how much, as `bench-table` prints them):

| Rows | Count | 0 | ≤0.3% | ≤1% | >1% |
|---|---:|---:|---:|---:|---:|
| Bytes, one thread, ≥100 M instructions | 134 | 113 | 20 | 1 | 0 |
| Bytes, one thread, 100 K–100 M | 224 | 214 | 7 | 2 | 1 |
| Bytes, one thread, <100 K | 52 | 48 | 2 | 2 | 0 |
| C references and system codecs, ≥100 M | 160 | 125 | 31 | 4 | 0 |
| C references and system codecs, 100 K–100 M | 211 | 198 | 7 | 4 | 2 |
| C references and system codecs, <100 K | 41 | 36 | 0 | 2 | 3 |
| Parallel and async rows (several threads) | 47 | 30 | 2 | 6 | 9 |
| `Allocations:` rows, mallocs | 56 | 56 (all 0) | | | |

The one-thread Bytes rows beyond 0.3%: Zstd encode L3 Main.js 85 → 86 M (+1.2%, the table's two digits), Inflate64
x-ray history 1 MB 120 → 121 M (+0.8%), Two passes deflate 1 + TLS JSON 1.6 KB 134 → 135 K, RSA public key 2048 parse
112 → 111 K, LZ4 raw and LZFSE decode JSON 1.6 KB −0.5%; the references move as much (LZVN decode JSON: Compression
−2.8%, HKDF-SHA256: CryptoKit −2.2%, LZRAVEN decode Main.js: Compression −1.6%). The parallel rows' synchronous forms,
whose code is identical, moved as much as the async ones (Parallel deflate 1 samba 8 lanes: sync +6.5%, task group
+5.9%, Dispatch +14.6%; Parallel Brotli q1 samba: sync +5.7%, Dispatch +3.8%): several threads' counts vary between
runs.

The dependents:

| Package | Rows | Result |
|---|---|---|
| NativeZipArchive | 13 inflate, decrypt, Zstd + CRC rows, Verify 2,000 parallel | all within 0.1% (bzip2 1,535 → 1,537 M, xz 1,427 → 1,429 M), but parallel verify −0.5%; mallocs equal (parallel verify 129 → 121) |
| NativeAEA | Decode segment 0, Make segment decoder, List | all 0.0%, but the 5 K-instruction "system" row +3.1% |
| HTTPBytes/Benchmarks | Body rows, `Allocations:Body_*` | 0.0%, but br quality 5 encode 182 → 183 M (+0.5%, `HTTPPayload`'s objects identical); 0 mallocs |
| Disk | Compressed, One file LZBITMAP, Xcode-like LZ*, Large file LZBITMAP | −1.5 to +0.7% (kernel instructions included; the uncompressed "plain" row +0.7%) |

## 2026-12-28: lz4 1.12 instead of 1.11.1

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, no other builds running. Baseline `lz4-112` (the LZ4 frame and `Stream source lz4` rows, now with cycles).

- **Nothing to decode differently.** With the options the fixtures ask for, 1.12 writes the same bytes as 1.11.1 where blocks are independent; linked blocks differ by less than 0.02% in size. All instruction counts are those of `sweep-after`, a run on the M3 Ultra (its times are a third lower:
  that's the machine).
- **Its default changed**: blocks of 256 KB that refer to the one before (`-B5 -BD`), where it was independent ones of 4 MB (`-B7 -BI`). The rows that measure 4 MB blocks pass those options now, and `LZ4 frame -B5 -BD` are new. The new default's files cost the same to decode (dickens, whole: 4.05 ms and 50 M
  instructions; 4.12 and 50 M for `-B7`), and their sizes are within 0.2%.
- **What it means for `.lz4` files from now on**: linked blocks can only be decoded in order, so files made with the default decode on one core, where independent ones take several (32 MiB of 256 KB blocks: 9.9 ms in order, 4.6 in parallel).
