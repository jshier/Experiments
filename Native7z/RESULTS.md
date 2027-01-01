# Native7z: results

7z extraction in Swift (NativeArchives/RESULTS.md, step 6): the container, every coder 7-Zip writes but
its experimental ones, and extraction through Disk. M1 Max, macOS 27.2, Xcode 27.3's toolchain (Swift 6.4), 7-Zip
26.06 (Homebrew's `7zz`) as the reference.

**Times here are provisional**: other agents were building and benchmarking throughout (load averages 20–120 on 10
cores), so walls moved 2x between identical runs. Instructions, CPU time, mallocs, and the comparisons with 7-Zip's
output are what this record stands on; the times are to be taken again on an idle machine.

## 2027-01-01: chunks of 8 MiB for large files (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load about 20, other builds beside it)

A file of 32 MiB and more is written in any order, a chunk where it belongs as soon as it's decoded. Chunks were 4 MiB, and macOS leaves most of such pieces, in many places at once, for `close`, when nothing else is left to do meanwhile; whole pieces of 8 MiB go to the disk as they're written
(`BytesCompression/RESULTS.md`, "in no order"). Five rounds in turn, the least (the most memory):

| | 4 MiB | 8 MiB |
|---|---:|---:|
| One 2 GB file (`one-file.7z`) | 1.054 s, 642 MiB | **0.794 s**, 746 MiB |
| `big.7z`, 4.8 GB | 0.979 s, 813 MiB | 0.916 s, 810 MiB |

CPU time and instructions are the same. Archives without such a file keep 4 MiB: their files would wait for larger chunks to fill. So do those read with less than 256 MiB for decoded data.

## 2026-12-31, evening: every archive against 7-Zip, all three ways (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2 to 6)

`./compare --mode extract`, `test`, and `one`, the 64 archives of `native7z-speed` against `7zz` 26.07. One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. Taken before the last change to files in any order ("Later the same day", below). 7-Zip's time divided by ours:

| | Faster on | Geometric mean | Least | Most |
|---|--:|--:|---|---|
| Extracting, every core | 64 of 64 | 2.30 | 1.06, `large-lzma-aes` | 24.1, `large-bzip2` |
| Testing, every core | 63 of 64 | 2.42 | 0.99, `large-lzma2-aes` | 47.1, `files-lz4` |
| Extracting, one thread | 61 of 64 | 1.39 | 0.96, `code-bcj2` | 3.65, `large-deflate64` |

The two behind on one thread are `code-bcj2` and `code-bcj2-aes` (142 ms and 137; 147 and 142), where 7-Zip has more CPU time than wall time, so isn't on one; a third (`code-arm64-aes`) is level. CPU time is less than 7-Zip's in each way on average: 1.32, 1.66, and 1.52 times.

## 2026-12-31: one large file, written in any order (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 to 7)

**A single large file packed with 7-Zip's own settings took six to seven times as long as 7-Zip needs**, in every version with runs, Unwrap 1.5.0 too, and no comparison had one: the largest file in `native7z-speed` was 128 MB, one block. `unwrap extract` and `7zz x` in turn, medians of 3 to 5; peak memory in MiB:

| Archive | before | now | 7-Zip |
|---|--:|--:|--:|
| 2 GB, `native7z-speed/one-file.7z`, blocks of 128 MB | 6.59 s, 775 (1.5.0: 7.15 s) | **1.06 s**, 638 | 1.16 s, 2,638 |
| 4 GB of Xcode's platforms, blocks of 128 MB | 12.34 s, 1,363 | **1.61 s**, 1,167 | 1.77 s, 4,458 |
| `big.7z`, 4.8 GB in runs of 16 MB (too few runs: below, "Later the same day") | 0.74 s, 761 | **0.73 s**, 765 | 1.00 s, 45 |

- **Why**: every run reserves at most `capacity / decoders` chunks (6 of 4 MiB here, 16 at most), and the file's one writer took the chunks in the file's order. A run of 32 chunks stood still after its first 6 until the writer had come to it, so that the runs decoded one after another. For the same reason `big.7z`, whose
  runs are 4 chunks, fell from 0.75 to 3.8 s between 512 and 320 MiB of chunks: no slope, a cliff where a run stops fitting.
- **Now** the writer of a file of 32 MiB or more takes whichever chunk is there and writes it where it belongs (`FolderTable.takeAny(file:)`, Disk's `FileOutput.write(_:at:)`); each chunk's CRC-32 is joined with the others' at the end (`CRC32.combine`). No decoder waits for those before it, so few chunks do for each.
- **What chunks need now** (`SevenZipDriver x … 0 MIB`): the 4 GB file takes 1.60 s with 256 MiB and 1.62 with 768, `big.7z` 1.10 and 0.75. Small runs written far apart cost APFS more than those in order, and setting the file's size first changes nothing. The default stays (below: 296,195 small items want it too). What 1,167 MiB are is the decoders' dictionaries, 32 of 32 MiB.
- **`big.7z` needs 765 MiB where 7-Zip needs 45**, and is 1.4 times as fast for it. With 128 MiB of chunks it takes 1.23 s and 163 MiB.
- Reserving whole runs instead, in order, gave 3.86 s for the 4 GB file: 6 decoders at a time then hold all there is.
- Chunks that two files share are taken in any order too. Kept back until the file's others were written, one was enough to stop a pool of two: the next run never got its buffers. And `wait(in:until:park:)`'s recheck mustn't take what it finds, as its documentation says: a chunk decoded between the two looks was lost, once in some ten extractions.
  `AnyOrderTests` hangs or fails with either mistake put back.

**Later the same day: only where a run is long.** The comparison's `big.7z` came out 3% slower than 1.5.0's, too little to be flagged; run again 20 times, its median was 0.774 against 0.751 s and its mean 0.92 against 0.75. Each version in turn, 16 to 20 rounds, the disk
settled (`sync`) before each run, medians: in order (1.5.0, and the build before this change) 0.76 to 0.93 s, in any order 0.88 to 1.15, with single runs of 1.3 to 5.9 s; the same CPU time. The disk is what moves (4.8 GB a run): only versions in turn say anything. Its
runs of 16 MiB fit in what a decoder may hold, so nothing ever stood still there, and chunks out of order only cost APFS. Now a file's chunks are taken in any order only if one of its runs doesn't fit (`FolderTable.hasLongRun(file:)`): `big.7z` 0.76 s where the build before had
0.76 and the one between 0.88, and the 2 GB archives as fast as before (1.05 to 1.25 s; BCJ2 1.72, Delta 2.98). The table above has a median of 3 to 5 runs for it: too few.

**Behind Delta and BCJ2**, which read what the runs decode to in order, the same thing cost as much, and there the runs have to wait. `Stages` reserves whole runs now, fewer at a time, and has as much memory for them as the machine has for whole units (`SystemResources.wholeUnitMemory`, 2 GiB here), unless less
was asked for. 2 GB of Xcode's platforms, medians of 5 in turn:

| 7-Zip's own settings and | before | whole runs, 1 GiB | and 2 GiB | 7-Zip |
|---|--:|--:|--:|--:|
| `-mf=BCJ2` | 7.47 s, 589 MiB | 2.74 s, 561 | **1.92 s**, 1,190 | 2.16 s, 2,234 |
| `-mf=Delta:4` | 10.04 s, 588 MiB | 3.99 s, 553 | **2.59 s**, 1,186 | 3.18 s, 2,381 |

**A review found that a file to be replaced was deleted before anything of the new one had been decoded** (the file was made when the writer asked whether it could be written in any order): a wrong password would have cost the old file. It's made at the first write now, as before, and a test has it (`replacedByNothing`).
exFAT and FAT write zeros up to where a write begins (4 MB at 400 MB: 177 ms, 408 MB written), so files there are written in order, as before; those on servers too.

`./compare --mode extract` (which had been left out of the last runs; three rounds): Native7z is faster on all 62 archives that were there, by 1.06 (LZMA, one thread's work) to 22.8 times, and on the two new ones by 1.11.

## 2026-12-30, evening: the same memory on 32 cores (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

Extracting 296,195 items (1.72 GB of 7z, Xcode's macOS platform and toolchain), median, by the memory for decoded chunks:

| Memory | Seconds |
|---:|---:|
| 192 MB | 17.2 |
| 384 | 12.3 |
| **768 (32 MiB a performance core)** | **10.8** |
| 1,536 | 10.5 |

So the rule holds with 24 performance cores. No difference by `decodingUnit`'s divisor (1 to 8: 0.047 s for blocks, 1.88 to 1.91 s for testing the large archive) or `dictionaryMemory` (512 MB to 2 GB). Nothing changed.

## 2026-12-30: memory for decoded chunks (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, quiet)

Extracting the 291,000 items of 776 MB, by `SystemResources.decodedChunkMemory`, three runs in turn:

| MiB | Median | Footprint |
|---:|---:|---:|
| 32 | 19.87 s | 460 MB |
| 64 | 19.71 s | 493 MB |
| 128 | 15.82 s | 540 MB |
| **256 (the default here: 32 a performance core, at least 256)** | 15.44 s | 686 MB |
| 512 | 15.49 s | 944 MB |

It stays: half as much costs 2.5%, and more buys nothing.

## 2026-12-29: a compact catalog (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 14)

Each entry was a struct of 230 bytes and a `String` of its own: 122 MB for the 291,000 items of a platform's SDK and toolchain (776 MB of 7z). The catalog has 32 bytes an entry, the names in one buffer, converted from UTF-16 at once, and times only of the kinds there are (`Entries.swift`); a `SevenZipEntry` is a place in it, as RAR's, ZIP's, and the cabinets' are,
and `pathUTF8` gives planning and listing the name without a string. An encoded header is decoded into memory reserved for all of it: growing left the last copy beside the next (and 116 MB of the peak below).

| `unwrap`, that archive, footprint | before | after |
|---|--:|--:|
| `list` | 333 MB | 205 MB |
| `test` | 377 MB | 253 MB |

| Benchmark | before | after |
|---|--:|--:|
| `Open-4000files`, instructions | 11.67 M | 9.72 M (−17%) |
| `Open-4000files`, cycles | 3.57 M | 3.26 M (−9%) |
| `Extract-solid-on-4000files-serial`, instructions | 4.895 G | 4.920 G (+0.5%) |

## 2026-12-29: a folder of DEFLATE or bzip2 on several cores (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5)

Neither can be cut into runs up front, so one folder was one core's work. A large one's compressor goes through BytesCompressionAsync's engine now (`Lanes.swift`), with as many tasks as the other folders leave idle (`DecodingShares`); filters behind it stay in the folder's worker. `unwrap`, 212 MB in one
folder: DEFLATE `test` 0.226 → 0.101 s and `extract` 0.242 → 0.123; bzip2 0.987 → 0.178 and 0.974 → 0.202. The table with memory and the other formats: `../BytesCompression/RESULTS.md`.

- Damage: blocks are handed out up to about a megabyte before it, and the engine doesn't say what a coder says. So a folder that fails is decoded again by its worker alone, and the failures are what they were.
- Not split: folders behind AES, a set's volumes that cut the stream, and 7-Zip-zstd's Zstandard (one frame).
- The first build gained nothing, and every test passed: a compressor that's the folder's *last* coder wasn't replaced by its feed, so each folder failed at once and was decoded alone. Tests count now what was given up (`onLanes`).
- Seen, and as before: an extraction loses the rest of a chunk (up to 4 MB) from the damage on, where `test` finds the intact files in it (41 against 62 of 95 files in a stream cut at two thirds).

## 2026-12-25: everything 7-Zip writes, timed against it (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3–5)

`./compare` on `TestData/native7z-speed` (`make-speed.sh`): every coder and filter, plain and behind 7zAES. `large-` is three files (64 MB of text, 48 MB of programs, 16 MB of random bytes) in one
folder, `files-` 3,000 small ones, `code-` a program behind a filter in one block, `blocks-` `large-`'s files in blocks of 4 MB or less (what 7-Zip writes by default with several threads). Zstandard, Brotli,
and LZ4 are timed against 7-Zip-zstd's `7zz`. Milliseconds, Native7z / 7-Zip (7-Zip's over Native7z's: above 1, Native7z is faster), the least of 3 rounds, of 11 for the near-ties.

| Archive | Test | Extract | Test, one thread |
|---|--:|--:|--:|
| `blocks-arm64` | 136 / 153 (1.12) | 140 / 163 (1.16) | 836 / 846 (1.01) |
| … AES | 132 / 155 (1.17) | 140 / 164 (1.17) | 839 / 833 (0.99) |
| `blocks-bcj` | 133 / 150 (1.13) | 133 / 157 (1.18) | 817 / 878 (1.07) |
| … AES | 132 / 153 (1.16) | 142 / 163 (1.15) | 830 / 878 (1.06) |
| `blocks-bcj2` | 131 / 164 (1.25) | 141 / 171 (1.21) | 788 / 836 (1.06) |
| … AES | 133 / 170 (1.28) | 144 / 183 (1.27) | 798 / 831 (1.04) |
| `blocks-brotli-bcj` | 54 / 68 (1.26) | 66 / 83 (1.26) | 305 / 321 (1.05) |
| … AES | 59 / 73 (1.24) | 76 / 96 (1.26) | 315 / 333 (1.06) |
| `blocks-delta4` | 232 / 289 (1.25) | 236 / 304 (1.29) | 1470 / 1526 (1.04) |
| … AES | 240 / 295 (1.23) | 247 / 308 (1.25) | 1481 / 1529 (1.03) |
| `blocks-lz4-bcj` | 26 / 58 (2.23) | 46 / 76 (1.65) | 82 / 123 (1.50) |
| … AES | 33 / 63 (1.91) | 53 / 82 (1.55) | 94 / 136 (1.45) |
| `blocks-plain` | 123 / 138 (1.12) | 128 / 149 (1.16) | 803 / 837 (1.04) |
| … AES | 134 / 145 (1.08) | 138 / 154 (1.12) | 812 / 843 (1.04) |
| `blocks-zstd-bcj` | 119 / 142 (1.19) | 124 / 161 (1.30) | 118 / 142 (1.20) |
| … AES | 134 / 155 (1.16) | 132 / 173 (1.31) | 127 / 153 (1.20) |
| `code-arm64` | 190 / 200 (1.05) | 193 / 208 (1.08) | 189 / 186 (0.98) |
| … AES | 194 / 206 (1.06) | 200 / 215 (1.07) | 195 / 190 (0.97) |
| `code-bcj` | 180 / 200 (1.11) | 184 / 208 (1.13) | 180 / 199 (1.11) |
| … AES | 186 / 205 (1.10) | 190 / 215 (1.13) | 186 / 205 (1.10) |
| `code-bcj2` | 187 / 205 (1.10) | 192 / 214 (1.11) | 188 / 175 (0.93) |
| … AES | 193 / 211 (1.09) | 198 / 221 (1.12) | 193 / 181 (0.94) |
| `code-delta4` | 244 / 308 (1.26) | 255 / 317 (1.24) | 244 / 254 (1.04) |
| … AES | 251 / 315 (1.25) | 255 / 323 (1.27) | 250 / 259 (1.04) |
| `files-brotli` | 21 / 448 (21.33) | 243 / 782 (3.22) | 47 / 47 (1.00) |
| … AES | 36 / 518 (14.39) | 258 / 816 (3.16) | 68 / 89 (1.31) |
| `files-bzip2` | 21 / 114 (5.43) | 243 / 530 (2.18) | 62 / 114 (1.84) |
| … AES | 31 / 159 (5.13) | 270 / 599 (2.22) | 76 / 160 (2.11) |
| `files-copy` | 17 / 20 (1.18) | 234 / 424 (1.81) | 15 / 19 (1.27) |
| … AES | 29 / 63 (2.17) | 241 / 496 (2.06) | 31 / 67 (2.16) |
| `files-deflate` | 17 / 54 (3.18) | 247 / 475 (1.92) | 30 / 54 (1.80) |
| … AES | 29 / 98 (3.38) | 245 / 530 (2.16) | 43 / 97 (2.26) |
| `files-lz4` | 18 / 465 (25.83) | 232 / 786 (3.39) | 20 / 28 (1.40) |
| … AES | 38 / 525 (13.82) | 245 / 823 (3.36) | 39 / 67 (1.72) |
| `files-lzma` | 25 / 96 (3.84) | 252 / 513 (2.04) | 94 / 96 (1.02) |
| … AES | 34 / 140 (4.12) | 256 / 578 (2.26) | 107 / 140 (1.31) |
| `files-lzma2` | 26 / 98 (3.77) | 241 / 513 (2.13) | 89 / 96 (1.08) |
| … AES | 41 / 148 (3.61) | 262 / 598 (2.28) | 107 / 139 (1.30) |
| `files-ppmd` | 67 / 438 (6.54) | 253 / 866 (3.42) | 408 / 438 (1.07) |
| … AES | 75 / 483 (6.44) | 279 / 956 (3.43) | 421 / 484 (1.15) |
| `files-zstd` | 18 / 33 (1.83) | 231 / 439 (1.90) | 31 / 32 (1.03) |
| … AES | 39 / 75 (1.92) | 251 / 524 (2.09) | 51 / 74 (1.45) |
| `large-brotli` | 52 / 52 (1.00) | 65 / 68 (1.05) | 292 / 292 (1.00) |
| … AES | 56 / 57 (1.02) | 74 / 71 (0.96) | 301 / 304 (1.01) |
| `large-bzip2` | 355 / 1175 (3.31) | 360 / 1189 (3.30) | 669 / 1779 (2.66) |
| … AES | 362 / 1174 (3.24) | 369 / 1191 (3.23) | 677 / 1781 (2.63) |
| `large-copy` | 18 / 32 (1.78) | 35 / 57 (1.63) | 23 / 32 (1.39) |
| … AES | 28 / 52 (1.86) | 42 / 76 (1.81) | 38 / 52 (1.37) |
| `large-deflate` | 105 / 456 (4.34) | 108 / 492 (4.56) | 156 / 456 (2.92) |
| … AES | 112 / 462 (4.12) | 116 / 499 (4.30) | 166 / 462 (2.78) |
| `large-deflate64` | 87 / 440 (5.06) | 91 / 469 (5.15) | 137 / 441 (3.22) |
| … AES | 94 / 446 (4.74) | 98 / 474 (4.84) | 147 / 445 (3.03) |
| `large-lz4` | 20 / 27 (1.35) | 40 / 47 (1.18) | 65 / 94 (1.45) |
| … AES | 26 / 36 (1.38) | 46 / 52 (1.13) | 76 / 106 (1.39) |
| `large-lzma` | 1002 / 1027 (1.02) | 1007 / 1054 (1.05) | 989 / 1023 (1.03) |
| … AES | 1005 / 1028 (1.02) | 1030 / 1064 (1.03) | 1007 / 1042 (1.03) |
| `large-lzma2` | 638 / 664 (1.04) | 648 / 689 (1.06) | 640 / 656 (1.02) |
| … AES | 649 / 679 (1.05) | 660 / 701 (1.06) | 650 / 658 (1.01) |
| `large-zstd` | 108 / 109 (1.01) | 109 / 126 (1.16) | 104 / 105 (1.01) |
| … AES | 113 / 116 (1.03) | 118 / 140 (1.19) | 113 / 116 (1.03) |

`large-ppmd` (one stream, 10.4 s): 1.07 with and without AES, 2 rounds.

- **Faster on all of it with every core, but for what's level**: large files in Zstandard (one frame, so one decoder: 1.00–1.01 tested, 1.16 extracted) and in Brotli (0.96–1.05, by the run).
- **With one thread, filters in front of one block are 2 to 7% slower than 7-Zip's `-mmt1`** (`code-arm64`, `code-bcj2`; `blocks-arm64-aes` 1%): it runs the filter on a second thread there all the same. In processor time Native7z is 4 to
  18% ahead on each of them.
- `files-zstd` takes more processor time than 7-Zip's (10 workers for 18 ms of work), as do others of the smallest.

What changed (before: 7-Zip's default for programs, a filter over blocks, 0.16–0.18; blocks behind AES as slow; blocks alone 0.86):

- **Folders split at their blocks behind AES and before a filter** (`Runs.swift`): CBC decrypts from any place, and a branch filter starts afresh where it provably remembers nothing.
- **Delta and BCJ2, which can't, read runs decoded side by side** (`Stages.swift`), with workers, a pool and a budget of their own.
- **Delta 16 bytes at a time** (0.18 to 0.03 s of processor time for 128 MB): it's what one core does in order while the others decode, so its rate is the ceiling on a machine with many. It was 0.7 GB/s, which 10 cores nearly
  reach; now about 4.
- **LZMA's loop** (`BytesCompression/RESULTS.md`): 12 to 14% fewer cycles on text and random bytes, which took `large-lzma` and `large-lzma2` from 0.93–0.97 to 1.02–1.05.

### For other machines

Nothing above is a number for this Mac: decoders, memory and the size of a run come from `SystemResources` (cores by level with each level's speed, cores to a cluster, memory, the disk's rate). New: `decodingUnit(of:decoders:)`,
the least a decoder takes at a time, from what the cores do together and how slow the slowest is.

| Machine | Cores | Worth, in its fastest cores | Run of a 128 MB folder | of 1 GB |
|---|---|--:|--:|--:|
| M1 | 4P + 4E | 5.6 | 3.0 MB | 16 MiB (the most) |
| M1 Max | 8P + 2E | 8.8 | 1.9 MB | 15 MB |
| M3 Ultra | 24P + 8E | 27.2 | 1 MiB (the least) | 4.9 MB |
| M5 Ultra, a guess | 12 + 24 at 0.7 | 28.8 | 1.04 MB | 8.1 MB |

Measured here, on 128 MB in blocks of 256 KB (tested, ms):

| Decoders | 1 | 2 | 4 | 6 | 8 | 9 | 10 |
|---|--:|--:|--:|--:|--:|--:|--:|
| | 1,105 | 577 | 304 | 210 | 165 | 154 | 146 |

| Least run, MB | 0.25 | 1 | 2 | 3 | 4 | 6 | 12 | 16 | 32 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| | 144 | 149 | 148 | 157 | 154 | 164 | 166 | 203 | 386 |

Eight performance cores do the work of 6.7; the two efficiency cores add about one more, half a core each (the model says 0.4, from an M3 Ultra). **Only this Mac was measured**: the other rows are what the rule chooses, checked by tests that
decode with those machines described (`otherMachines`, `DecodingResourcesTests`), not timed. The M5's second level (0.7) is an assumption. `./compare` on an M1 and an Ultra would settle both.

### Tests

New: blocks behind every filter, plain and encrypted (26 archives, `make-fixtures.sh`), fresh starts as a property, tiny and uneven blocks with the least memory, damage behind Delta, Delta against its definition at all 256 distances. A review
found a deadlock (uneven blocks, one or two decoders) and intact files called damaged in a damaged Delta folder; both have a test that failed before the fix. Full suite in debug and with `BULK_TESTS` in release; thresholds hold.

## 2026-12-25: 7zAES clears the stack a stretch at a time (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 60–120 from other agents: counts only)

`AESStream.read` copied the keys for each call, and cleared the copy and 16 KB of stack after it; `reset` cleared 16 KB more. Now it decrypts with the keys where they are, and
`FolderStream.fill` clears the stack once after a stretch of reads that decrypted: before its caller can suspend and go on on another thread, which would leave this one's as it is.
3,000 files of 100 to 999 random bytes, `7zz a -mx0 -ppass` (a folder each), whole `unwrap` processes, the least of 5:

| Instructions | Before | After |
|---|--:|--:|
| `unwrap test` | 207.2 M | 198.5 M (−4.2%, 2,900 a file) |
| `unwrap extract` | 3,585 M | 3,583 M |
| `unwrap test`, the same files in one LZMA2 folder | 117.5 M | 117.0 M |

Half of it is BytesCrypto's `eraseDeadStack`, which writes its room once now. `KeyResidueTests` reads one stream on two threads by turns and looks through both stacks for the round keys: none, and as many as
581 words of 8 bytes on each without the clearing.

## 2026-12-25: x86's filters look for opcodes 16 bytes at a time (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7–17 from another agent: counts only)

BCJ finds its next E8 or E9 with BytesCompression's `X86Calls.next`, and BCJ2 its next marker with `X86Calls.nextBranch`, then copies the run up to it
whole. BCJ's two small tables are a bit mask and a count of leading zeros. `verify` of 190,732,496 bytes of x86_64 system programs, packed by 7zz 26 with
BCJ and BCJ2 over Copy (so the figures include the copy and the CRC), best of 3:

| Per byte | Before | After |
|---|--:|--:|
| BCJ, instructions | 14.54 | 2.36 |
| BCJ, cycles | 2.54 | 1.03 |
| BCJ2, instructions | 25.26 | 12.65 |
| BCJ2, cycles | 4.29 | 2.88 |

Mallocs as before (17 and 27). `next` over a buffer's pointer (`withUnsafeBytes`) left its closure a second call for each opcode: 2.64. What's left of BCJ2
is per marker: its bit, and the coders' `consume`s.

## What's there

| Part | Files | Notes |
|---|---|---|
| Container | `HeaderParser.swift`, `Database.swift`, `SevenZipArchive.swift` | Signature header (its CRC), the next header (its CRC), plain or encoded (any coder chain, encrypted with 7zAES too); archive properties skipped; streams info (pack, unpack: folders, coders, bindings, packed inputs; substreams: counts, sizes, CRCs); files info (empty streams, empty files, anti items, UTF-16LE names, three times, attributes with the Unix extension, `kDummy` and unknown properties skipped) |
| Coders | `CodecStreams.swift`, `PPMd.swift`, `Filters.swift`, `BCJ2.swift`, `AES.swift`, `Streams.swift`, `FolderDecoder.swift` | Copy, LZMA, LZMA2, Deflate, Deflate64, BZip2 (BytesCompression's decoders), PPMd (variant H with 7-Zip's range coder, ported from `Ppmd7.c`/`Ppmd7Dec.c`), BCJ (x86), BCJ2, ARM, ARMT, ARM64, PPC, SPARC, IA64, RISCV, Delta, Swap2, Swap4, 7zAES (SHA-256 key derivation, AES-256-CBC by BytesCrypto's `AES.CBCDecryptor`) |
| Extraction | `Extraction.swift`, `ContentSource.swift`, `Segments.swift`, `Verification.swift` | Disk's `Extraction.run`: small single-file folders decoded by the writers; solid folders and large files' folders by folder workers, each folder (and each LZMA2 block) in parallel, into chunks the writers write as they arrive; stored (Copy) folders written from the mapping |

Volumes (`.7z.001`, …) and the forks' Zstandard, Brotli, and LZ4 are read since 2026-12-22 (below).

Refused, each with an error naming it: coders 7-Zip itself doesn't have or marks experimental (LZ5 and Lizard from the
forks; AES256CBC; Rar's: `unsupportedMethod(id, entry)` with 7-Zip's name for the ID), coders with several outputs, header data kept in additional streams
(`External`), a folder over 4 TiB. Anti items are listed (`isAnti`) and skipped.

Names: 7-Zip on macOS separates components with `/` only; a `\` is part of a name (measured: `7zz x` of an archive
holding `a\b.txt` makes the file `a\b.txt`). A leading `/` and `.`/`..` components are removed (Disk's
`EntryPath.sanitize`, as 7-Zip's `Correct_FsPath` drops them).

Modes and times as `7zz x` leaves them (measured against its extraction of every fixture): the archived Unix mode less
the umask (`0664` → `0644`), directories always owner-writable (`0555` → `0755`, as 7-Zip makes them; `0700` stays),
special bits only when asked; without a Unix mode, 0644/0755 less the umask, a read-only attribute taking the write bits
off; modification, access, and creation times when stored; links get their times too (7-Zip sets them).

## Tests against 7-Zip

`TestData/native7z-formats` (`Tests/Native7zTests/Fixtures/make-fixtures.sh`, 7zz and Perl; 114 MB): 51 archives and
a three-volume one over a
sample tree (text, random and zero bytes, an empty file and directory, modes 0755/0600/0444/0664 and a 0700 and 0555
directory, symbolic links to a file, a directory, and nothing, NFC and NFD names, CJK and emoji names, a `\` in a name,
a 40-level deep tree, times in 1969, 2000, and 2100), real code for the filters (macOS's `ls`, both slices, and random
bytes), each archive with 7-Zip's listing (`-slt`) and a manifest of the tree `7zz x` extracted (type, mode, size,
mtime, SHA-256 or link target). Extraction matches 7-Zip's item by item on all 38 archives with manifests: every coder
and filter, solid, non-solid, and `-ms=e`, headers plain, compressed, and encrypted, times, BCJ2 over LZMA and PPMd,
7zAES over LZMA2, Copy, PPMd, and BCJ2.

| Suite | What |
|---|---|
| `ArchiveTests` | Listings as 7-Zip's (paths, sizes, CRCs, kinds); entries read alone; link targets; encrypted headers (no password, wrong password: `incorrectPassword("header")`); encrypted data (lists without a password, `needsPassword`, `checkPassword()`), anti items, an empty archive |
| `ExtractionTests` | Every fixture against 7-Zip's tree; few writers and decoders with a pool of two chunks; segments reserving in order (64 KiB chunks, a segment per LZMA2 block, pools of 2–8 chunks); no password and a wrong one (every entry a password failure); a damaged stored file (its CRC fails, it's removed, the rest extracted; stopping at it throws); cancellation at 0, 2, and 10 ms; anti items skipped; every fixture verified |
| `HostileTests` | Headers made by hand: a valid one; coder loops (left unreachable: refused); bindings to inputs and coders that don't exist; 2^30 folders and files, a 1 TiB pack stream, a 2^62 Copy folder, a 2^50 LZMA folder, 65 coders, a million inputs, an unknown method (named) |
| `DamageTests` | Every 300th cut of five small archives fails to open; every byte of them flipped: it fails to open, or verifying finds the damage, or every entry reads the same (padding) |
| `Native7zBulkTests` (`.bulk`) | A 4.5 GiB file (`7zz a -si`): extracted, its SHA-256 checked, verified; 3,000 small files solid and not; every writer count 1–10 × decoder counts with pools of 2–16 chunks; every cut of the small archives; data damaged at 64 places in six archives, all caught |

Release: 31 tests in 7 s (bulk: 18 s more, 4.5 GiB written). Debug: the PPMd and bzip2 fixtures (tens of seconds each
in a debug build) are compared in optimized runs only.

Breaking a check made its test fail: the CRC check after a file's last write (`damagedFileFailsItsCRCAndIsRemoved`:
the file stayed, nothing failed), the folder graph's reachability (`bindingLoopsAreRefused`), the expansion bound on
folder sizes (before it existed, `hugeCountsAndSizesAreRefused` grew to 26 GB resident: a 2^62-byte folder's chunk
table). Breaking the pool's reservation order (any segment reserving when there's room) didn't fail
`segmentsReserveInOrder`: the deadlock needs a worker preempted between claiming a segment and reserving for it.

## Performance

### The corpora against `7zz x`

`~/Scratch/archives-measure.noindex/corpora`, compressed by `7zz a -snl` (its defaults: LZMA2 at level 5, a 32 MiB
dictionary, 128 MiB blocks with dictionary resets from its multithreaded encoder, solid) and with `-ms=off`. Extracted by
`7zz x -snld20` (it refuses links through links otherwise) and by Native7z (`driver x`, its defaults: Disk's writers,
a folder worker per performance core, 768 MiB of chunks), output on the internal SSD.

Three interleaved rounds each (`~/Scratch/step6-7z.noindex/compare.sh 3 …`, load average about 10 on 10 cores: other
agents' work), the fastest wall of three, with each tool's CPU and instructions (whole process, from `time -l`):

| Archive | `7zz x` wall | Native7z wall | | 7zz user + sys | Native7z user + sys | 7zz instructions | Native7z instructions | 7zz peak RSS | Native7z peak RSS |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| A (solid) | 2.54 s | **1.02 s** | 2.5x | 2.66 s | 2.54 s | 22.9 G | 21.1 G | 288 MiB | 216 MiB |
| A (`-ms=off`) | 4.02 s | **1.19 s** | 3.4x | 4.04 s | 4.30 s | 31.4 G | 33.9 G | 24 MiB | 165 MiB |
| B (solid) | 0.15 s | **0.08 s** | 1.9x | 0.27 s | 0.24 s | 1.86 G | 1.78 G | 496 MiB | 341 MiB |
| B (`-ms=off`) | 0.27 s | **0.07 s** | 3.9x | 0.26 s | 0.27 s | 1.85 G | 1.95 G | 211 MiB | 280 MiB |
| C | 0.37 s | **0.26 s** | 1.4x | 0.78 s | 0.69 s | 5.07 G | 4.57 G | 1,565 MiB | 1,098 MiB |
| C (`-ms=off`) | 0.37 s | **0.26 s** | 1.4x | 0.77 s | 0.69 s | 5.03 G | 4.57 G | 1,565 MiB | 1,098 MiB |

Every tree compared with 7-Zip's first (no failures: 18,224 files, 291 directories, 1,219 links for A). Where the time
goes: A's file creation (1.8–2.2 s of system time for either tool) runs on Disk's writers in parallel while one folder
worker per LZMA2 block decodes, where `7zz` creates files one at a time; B's and C's blocks decode in parallel (8 for
C) as 7-Zip's own decoder does, and their writes overlap the decoding. Instructions are within ±8% of 7-Zip's: more for
A without solid mode (19,443 folders, each through the xz framing's two CRCs and a window sized for it: per-folder
cost to look at), fewer elsewhere. Memory: the writers' 8 MiB buffers and windows (A without solid mode), and up to
768 MiB of chunks waiting for the writer of one 1 GB file (C; 7zz holds more).

The archives: A is one solid folder of 266 MB in three LZMA2 blocks (128, 128, 5 MiB); A without solid mode is 19,443
folders; B (six files, 335 MB) one folder of three blocks; C (one 1 GB file) one folder of eight blocks, the same
archive either way.

**Through `nunarchive -d`, idle (2026-11-27, after the step-6 review's fixes; `hyperfine`, 3 runs,
`NativeArchives/RESULTS.md`, step 6):** A 1.05 s against `7zz x` 2.22 (non-solid 1.22 against 3.96), B 94 ms ± 14%
against 153 (non-solid 75 against 277), C 256 against 368 (non-solid 263 against 366): the same ratios under no load.
The review (9 findings: two traps, a 2 GB reservation from a claimed link, passwords and damage told apart, `./a`
ordered with `a`) is in LESSONS.md, "7z extraction".

### Benchmarks (package-benchmark, `n7z-first`)

| Row | Instructions | Mallocs | Notes |
|---|---:|---:|---|
| Open-1000files | 7.7 M | 1,090 | the encoded header (LZMA) decoded and parsed: one `String` per name |
| Open-4000files | 29 M | 4,090 | |
| Extract-solid-off-1000files | 1.25 G | 365 | 1,000 folders, each decoded by its writer |
| Extract-solid-off-4000files | 4.89 G | 365 | **no malloc per entry** |
| Extract-solid-on-1000files | 1.15 G | 333 | one solid folder: a folder worker, writers reading its chunks |
| Extract-solid-on-4000files | 4.47 G | 339 | +6 for 3,000 entries: per chunk (a chunk's buffer and the table), none per entry |
| Verify-lzma2 | 159 M | 17 | the 5 MB sample tree (7zz `t`: 143 M) |
| Verify-lzma | 403 M | 17 | raw LZMA range-codes the random megabyte (7zz: 310 M) |
| Verify-ppmd | 4.58 G | 19 | 7zz: 3.64 G |
| Verify-bzip2 | 286 M | 16 | 7zz: 428 M |
| Verify-deflate | 16 M | 18 | 7zz: 87 M |
| Verify-aes | 166 M | 22 | LZMA2 and AES-256-CBC, the key derived once (7zz: 166 M; 162 M on BytesCrypto's CBC, 2026-12-10) |
| Verify-filter-bcj2 | 35 M | 35 | 7zz: 49 M |
| Verify-filter-bcj / arm64 / delta4 | 33 / 24 / 38 M | 20–21 | |

Thresholds (`Thresholds/Native7zBenchmarks.Extract-*`): mallocs at the 1,000- and 4,000-file rows' counts, ±8.

### Hot loops

- PPMd's decoder: its tables were arrays stored in the decoder, and every write checked their uniqueness (a call each:
  256 for every escape's mask reset, `_ArrayBuffer._consumeAndCreateNew` on the cold path); in one allocation of their
  own written through pointers (`RawTable`), `Tools/calls` finds no call in `decodeSymbol`, `updateModel`, `rescale`,
  or `createSuccessors` but each other and `memmove` (units moved). 1.26x 7-Zip's instructions on the sample tree.
- Filters: `Tools/loops`: ARM64's loop is vectorized by LLVM (128-bit with lane moves), the x86 converter's scan for
  E8/E9 is `X86Calls`' (2026-12-25; 7zz 26 uses BCJ by default for x86 programs).
- The extraction paths: no `swift_allocObject` in planning, a writer's decode, or a chunk's write in the steady state
  (the benchmarks' mallocs); the coder objects of a folder like the last are reused, properties read in place, 7zAES's
  key and decryptor kept for a folder with the same properties. BCJ2's bit models moved out of an array the same way
  (`Tools/calls`: no uniqueness checks left in `decodeBit`).

## Step 7 (2026-11-28): an archive's own duplicates through Disk (baselines `step7-before` → `step7-after`)

M1 Max, other agents building throughout: instructions and mallocs only.

**What changed.** Native7z's own ordering is gone (`claims`, `Contents.replaces`, `SourceState.waitUntilWritten`): it
keyed on the cleaned path's `String`, so `./a` and `a` were ordered but case pairs and NFC/NFD pairs raced (whichever
writer finished last won). Disk decides now, folded and confirmed by the volume: `SevenZipExtractionOptions.duplicates`
(`DuplicatePolicy`, default `.keepLast`) goes into `ExtractionSettings`. Links are planned in archive order: a stored or
small folder's link at once (`symbolicLink`), a solid folder's with `reserveSymbolicLink` (its path claimed in order)
and `fillSymbolicLink` once its folder is decoded; a reserved link whose target fails (CRC, decoding) is one failure, its
own (Disk's "reserved without a target" for it is left out). `report.topLevelNames` is the archive's names decomposed
(`fileSystemRepresentation`, only non-ASCII first components, once per distinct one), as Archive Utility counts a 7z's.
A package-level `beforeWrite` hook on the options lets tests hold back one entry's writer.

**7-Zip, probed** (`~/Scratch/step7-zip7z.noindex/probe/run-probes.sh`, the step-7 measurement's `a`–`e` archives, case-
insensitive APFS): `7zz x` without `-y` asks at the first duplicate ("Would you like to replace…") and exits 255 at EOF
with the first kept; `-y` and `-aoa`: the later wins (the later name's spelling: `README.txt`, `e` + U+0301); `-aos`: the
first. `e.7z` (the directory `DATA`, `DATA/x.txt`, then the file `data`): `-y` replaces the directory with the file and
fails `x.txt` (errno 20, exit 2); `-aos` keeps the directory. The default here is `-y`'s, `.keepLast`; unlike 7-Zip, Disk
never replaces a directory with a file (the later fails without stopping: the plan's decision 2).

**Tests** (`DuplicateTests`, fast; every case in two layouts, a Copy folder per item and one solid LZMA2 folder, and
three forced orders: the earlier file's writer held back 60 ms, the later's, or both queued behind a held file with one
writer): one name twice, `a.txt`/`./a.txt`, `d/a.txt`/`d//a.txt`, a case pair, an NFC/NFD pair, a pair in a
subdirectory, under each policy (content, `duplicatesDropped`, the failure); directories twice (merged), a file then
`DATA/x.txt` and the directory first (`e.7z`'s order); a link then a file, a file then a link, a link with a file
beneath (nothing written through it); a solid folder's link failing its CRC (one failure); progress reaching its totals
under each policy and layout; `.fail` thrown after everything else; the default; top-level names (NFC/NFD one name, a
case pair two). `namesThatCleanToOnePathAreOrdered` (20 repetitions) is replaced by the forced orders. Bulk
(`SDKShapedBulkTests`): `sdk.7z` against `7zz x -snld20`'s manifest, item by item: 6,649 items, one deliberate
difference (vecLib.framework's link target as stored, `//`; 7zz writes `/`).

Each fix broken once, its test seen failing: the policy not passed to Disk (`collidingFiles`, `linksTakeTheirPlaceInOrder`,
`failingDuplicatesThrowAfterEverythingElse`: 100+ issues); links planned after the files (`linksTakeTheirPlaceInOrder`,
both layouts, every policy); the top-level names left as Disk counted them (`topLevelNamesAreCountedDecomposed`); Disk's
failure for an unfilled reservation kept (`aReservedLinkThatFailsIsOneFailure`: two failures).

**Numbers** (`Tools/bench-table . step7-before step7-after`):

| Row | Instructions | Mallocs |
|---|---|---|
| Extract-solid-off-1000files | 1,262 M → 1,253 M (−0.7%) | 466 → 454 |
| Extract-solid-off-4000files | 4,928 M → 4,907 M (−0.4%) | 469 → 455 |
| Extract-solid-on-1000files | 1,157 M → 1,154 M (−0.3%) | 434 → 422 |
| Extract-solid-on-4000files | 4,513 M → 4,500 M (−0.3%) | 443 → 429 |
| Extract-sdk-shaped (new: 6,649 items, 91 MB, one solid folder) | 9,739 M | 10,478–10,495 |

Mallocs stay flat in the entry count (−12 to −14: the claims dictionary and the completion record). The thresholds were
re-taken: they were already past their ±8 before this change (333/339/365/365 at `n7z-first`; 434–469 at
`step7-before`, a flat +100 from Disk's step-7 work, not per entry), now 422/429/454/455, and the new row's 10,480 (±32:
its samples spread 17). The SDK row's mallocs (about 1.6 an item) are Disk's or the layout's, not per-entry planning
here: NativeZip's `zip -ry` row of the same tree has about as many (10 K); not attributed yet (`Tools/allocations
--history`).

## The parsing plan (2026-12-06, M3 Ultra, Swift 6.4.4; baselines `pr-1206-before` → `parsing-1206-after`)

The 2026-12-06 parsing work, item B2: the signature header as a `@BinaryRecord` (its start-header CRC
over `bytes(since:)`), `number()` as one leading-ones count plus one `read(UInt64.self, byteCount:)` inlined into its
callers (34 out-of-line calls → 0), coder flags and 7zAES properties as `@BitFields`, names through
`read(utf16TerminatedBy:)` borrowed from the header instead of a `[UInt16]` per name, `SevenZipArchive.hasMagic`.
Differential tests against the old parsers (`HeaderParserDifferentialTests`).

| Row | Instructions | Mallocs |
|---|---:|---:|
| Open-1000files | 7.64 M → 3.64 M (−52.4%) | 1,090 → 45 |
| Open-4000files | 29 M → 14 M (−51.7%) | 4,090 → 45 |
| Extract-sdk-shaped | 9.76 G → 9.94 G (+1.9%) | 2,947 → 2,964 |

Opening no longer allocates per entry (a name's array was the one per file). The extraction rows moved −0.1% to
+0.6% in instructions and up to +5 mallocs, except the SDK-shaped row's +1.9% (not traced: its extraction is mostly
Disk's and the codecs', which changed in the same plan). Times weren't compared across runs.

## 7zAES on BytesCrypto's `AES.CBCDecryptor` (2026-12-10, M3 Ultra, Swift 6.4.4; baselines `n7z-before` → `n7z-after`)

`AESDecryptor` (its key schedule, the table-based portable inverse cipher, the CBC loop) and the `CNative7z` target
are gone: `AESStream` keeps an `AES.CBCDecryptor` (its chain carried between reads, `reset(iv:)` on a restart) and
decrypts the last partial block into a 16-byte `pending` through the same decryptor. The portable path is now
BytesCrypto's bitsliced inverse cipher, constant-time (`Tools/calls --loads` found 16 table-indexed loads in the old
`decryptPortably` and 8 in its key schedule).

| Row | Before | After |
|---|---:|---:|
| AES-256-CBC 1 MB (a probe, both in one run) | 5.02 M instr, 336 µs | 1.97 M instr, 71 µs |
| Verify-aes | 166.3 M instr | 161.7 M instr (−2.8%) |

The old loop read `keys[round]` from a stored `InlineArray` with the loop's variable (copied per access, LESSONS.md
2026-11-29). Verify-aes's times (12.8 and 13.2 ms) were taken on a loaded machine: not compared. Tests: 50 in 9 suites
pass, debug and release (the `AESTests` suite moved to BytesCrypto's `AESDecryptionTests`).

## Shared primitives, a decoder budget, raw LZMA2 (2026-12-10, M3 Ultra, macOS 27.2.1, Swift 6.4.4; baselines `c2-before` → `c2-after`)

`NativeArchives/ARCHITECTURE.md`'s shared shape, phase C2. Native7z's own copies gave way to the shared ones:
`ChunkPool` → BytesAsync's `AsyncSegmentBufferPool`, the claim loops → `forEachClaimed`, planning beside the workers →
`withBackgroundWork`, writer slots → Disk's `WriterLocal`, the driver → `Extraction.run(…mappingDisk:)` with
`ExpectedWork` and `EntryError.flattened`, the header primitives' do/catch → `rethrowing(as:)`, the number reader →
`SevenZipNumber: IntegerEncoding` (the tests' builders write with `append(_:as: .sevenZip)`), FILETIME →
`Timestamp(windowsFileTime:)`. LZMA2 is decoded raw (`.lzma2(dictionarySize:sizeHint:)`), with no synthesized xz header.
New: `decoderMemory` (1 GiB), the decoders' windows and models estimated from the header (`FolderDecoder.memory`): the
folder workers take an `AsyncOrderedByteBudget` share per segment in segment order (after the pool's reservation,
in the same order); writers and verification take an arrival-order share for models over 20 MiB. `verify` throws
`cancelled` instead of returning partial results. Options embed Disk's `ExtractionSettings` as `disk` (defaults
unchanged; `collectsTimings` is now honoured).

| Row | Instructions | Mallocs |
|---|---:|---:|
| Open-1000files | 3.633 M → 3.635 M (+0.06%) | 45 → 45 |
| Open-4000files | 13.83 M → 13.84 M (+0.06%) | 45 → 45 |
| Verify-* (13 rows) | −0.33% to −0.00%; copy −1.33% | +1 each; copy +24, lzma2-nonsolid +24 |
| Verify-large-lzma (new) | 7.46 G (613 ms: 192 MiB at 330 MB/s) | — |
| Extract-solid-off-1000files | 1.203 G → 1.199 G (−0.36%) | 1,054 → 1,040 |
| Extract-solid-off-4000files | 4.658 G → 4.674 G (+0.34%) | 1,600 → 1,600 |
| Extract-solid-on-1000files | 1.104 G → 1.102 G (−0.19%) | 859 → 816 |
| Extract-solid-on-4000files | 4.235 G → 4.226 G (−0.20%) | 1,427 → 1,381 |
| Extract-sdk-shaped | 10.30 G → 9.73 G (−5.6%) | 2,926 → 2,843 |

Minimums of each row. Raw LZMA2 saved little here (Verify-lzma2 −0.03%, -blocks −0.01%, -nonsolid −0.07%: one header
and CRC per folder). The Verify rows' extra mallocs are one per call (the budget) and one per worker (24 on this
machine for archives of many folders); not traced: `forEachClaimed`'s body is a nested async call where the old loop was
inline, likely a second task-allocator slab per child task. Times weren't compared (load averages 9–17).

A first after-run measured Extract +0.8% to +3.6% instructions: `MappedFile.ReadAhead` in `StreamInput.consume`
(`madvise` per window), and every -mx5 LZMA2 segment's 20 MiB window freed and faulted in again (the kept-memory limit
was 16 MiB, below a 16 MiB dictionary's window; the review found it). Both gone in the table above.

Read-ahead, measured cold before deciding (plan: adopt only at ≥5% on a cold `-t`): `native7z-large` (new,
`Benchmarks/Fixtures/make-large.sh`: 192 MiB of rar-corpora's VTK mesh from its 256th MiB, one LZMA folder from `7zz a
-m0=LZMA:d=32m -mmt=1`, 16.1 MB packed), verified from a fresh APFS clone (`COPYFILE_CLONE`: a new vnode, nothing
cached) then again warm, 8 interleaved rounds per build, load 9–12:

| Build | Cold median (min) | Warm median (min) |
|---|---:|---:|
| With read-ahead | 0.604 s (0.599) | 0.597 s (0.581) |
| Without | 0.622 s (0.598) | 0.595 s (0.579) |

−2.8% cold by median and nothing by minimum: the packed stream arrives far faster than LZMA decodes it (16 MB at about
26 MB/s consumed). Not adopted; `StreamInput` is unchanged.

The malloc thresholds (`Thresholds/`, 258–872) fail before and after alike (c2-before: 859–2,926): they were recorded
with fewer cores (the counts scale with the workers). Not re-recorded here.

Review (an adversarial read-only agent with probes: 216 random-time cancellations, 300 runs with a flipped byte in
block segments, verification cancelled at 10 delays, every one ending without a hang or a clean partial result):
fixed the kept-memory limit (16 MiB + `lzmaRoom`, so -mx5 windows stay), the folder workers' release order (memory
freed before its share goes back), the writers' budget closed when planning fails (a waiting writer gives up), and
verification's share for folders with no entries (none taken); documented that models up to 20 MiB stay with their
decoders outside the budget. Tests: 54 in 9 suites (new: `decoderMemoryIsBounded` ×3, `verificationThrowsWhenCancelled`
×3, `diskSettingsReachTheExtraction`, `aLimitIsNotCorruption`; `numbersAtEveryWidth` now round-trips through the
parser against the old writer); the cancellation check broken once failed all three of its cases.

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (the section above, with Bytes', Disk's, and BytesCompression's
changes): the full suite in a worktree at 26c0059 and in a frozen copy of the working tree, one after the other.
Judged by instructions and mallocs only (Spotlight and another agent's tests were running).

| Row (p50s, `Tools/bench-table`) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| Extract-sdk-shaped | 10 G | 10 G | 0% | 2,925 | 2,865 |
| Extract-solid-off-1000files | 1.189 G | 1.19 G | +0.1% | 1,061 | 1,067 |
| Extract-solid-off-4000files | 4.626 G | 4.618 G | -0.2% | 1,622 | 1,631 |
| Extract-solid-on-1000files | 1.087 G | 1.071 G | -1.5% | 861 | 817 |
| Extract-solid-on-4000files | 4.198 G | 4.194 G | -0.1% | 1,430 | 1,386 |
| Open-1000files | 3.629 M | 3.631 M | +0.1% | 45 | 45 |
| Open-4000files | 14 M | 14 M | 0% | 45 | 45 |
| Verify-aes | 166 M | 162 M | -2.4% | 22 | 23 |
| Verify-bzip2 | 285 M | 285 M | 0% | 16 | 17 |
| Verify-copy | 3.146 M | 2.879 M | -8.5% | 151 | 172 |
| Verify-deflate | 16 M | 16 M | 0% | 18 | 19 |
| Verify-deflate64 | 16 M | 16 M | 0% | 18 | 19 |
| Verify-filter-arm64 | 24 M | 24 M | 0% | 20 | 21 |
| Verify-filter-bcj | 33 M | 33 M | 0% | 20 | 21 |
| Verify-filter-bcj2 | 34 M | 34 M | 0% | 36 | 37 |
| Verify-filter-delta4 | 38 M | 38 M | 0% | 21 | 22 |
| Verify-large-lzma | - | 7.465 G |  | - | - |
| Verify-lzma | 403 M | 403 M | 0% | 17 | 18 |
| Verify-lzma2 | 159 M | 159 M | 0% | 17 | 18 |
| Verify-lzma2-blocks | 452 M | 452 M | 0% | 13 | 14 |
| Verify-lzma2-nonsolid | 152 M | 151 M | -0.7% | 162 | 186 |
| Verify-ppmd | 4.576 G | 4.576 G | 0% | 19 | 20 |

No instruction count rose more than 0.3% (minimums); AES −2.8% and the copy coder −8.2% (minimums). Verification gained
one malloc per worker, as expected from `forEachClaimed`: +1 for the one-folder archives, and +15 to +24 (minimums 148
→ 163 and 162 → 186) for `copy` and `lzma2-nonsolid`, whose 22 folders start 22 workers (`DiskDefaults.writers`, 24
here). The extractions' mallocs are flat or down (solid-on −44 to −45, sdk-shaped −71 at the minimum).

**Thresholds re-taken for this machine** (they were recorded with fewer cores and failed here before this change set,
2026-12-10 above): `thresholds update sweep-after`, `mallocCountTotal` kept. solid-on 258 → 821 (1,000 files) and 264
→ 1,388 (4,000), solid-off 290 → 1,080 and 291 → 1,645, sdk-shaped 872 → 2,922. The counts follow Disk's writers (24
by default here: the performance cores), so these are for an **M3 Ultra (24 performance cores, 32 in all)**; another
Mac needs its own `thresholds update`. sdk-shaped's p90 read 2,890, 2,913, 2,951, and 2,955 in four runs of the after
tree: 2,922 is their middle (the update's single run gave 2,890). **The tolerances (±8, ±32) are narrower than this
machine's spread** (the 1,000-file rows' samples span about 40 in one run; sdk-shaped's p90 65 across runs), so
`thresholds check` fails now and then on one row: of two checks after the update, the first failed sdk-shaped (2,955
against 2,890 ± 32, before it was centered) and the second `Extract-solid-off-1000files` (1,069 against 1,080 ± 8, an
improvement). So the tolerances are now ±32 for the file rows and ±64 for sdk-shaped, wider than the spread and far
below a malloc per entry (1,000–6,649). (Both trees' rows grow by about 570 from 1,000 to 4,000 files: not from this change set, not attributed here.)

## Malloc/syscall round, phase B (2026-12-11, baselines `b-before` → `b-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

On top of phase A (Bytes' lazy `WaiterQueue` and lazy `forEachClaimed` state, one-malloc `RawStorage`, Disk's
allocation-free lanes; `b-before` already has them: sdk-shaped 2,865 → 1,414 against `sweep-after`):

- Verification sizes its workers by the work: at most the folders with data and one per MiB they decode to (each
  worker makes its coders and a 1 MiB buffer); the folders' entries in one flat index (`FolderEntries`: starts and
  entries, two arrays) instead of an array per folder; the decoder budget made only when a folder's model needs it;
  failures concatenated and sorted only with several workers.
- Extraction: reserved links keep their entry, not a copy of their path (made again only for an event or a failure);
  `record.links` reserved; `settings.expectedWork` set, and the writers clamped as Disk clamps them (one per entry and
  per MiB) before the source's per-writer slots are made.
- `FolderTable`: the links' targets in one zeroed `RawStorage` arena instead of an array per link, copied by the
  publishing worker before it takes the lock (while it still owns the chunk's buffer; each byte is one chunk's), and
  only for the links overlapping the chunk (a binary search), where every link was scanned per chunk under the lock.
  `fillLinks` finds a link by binary search (was `firstIndex`, quadratic in a folder's links). `publish`'s
  `removeAll(where:)` needed no change: phase A made one match allocation-free.
- LZMA/LZMA2 decoders start with `Decompressor(minimumWindowSize:)` at the largest LZMA output among folders a writer
  decodes whole, capped at `ExtractionLayout.decodedLimit` (8 MiB; a review found a hostile inner coder could claim
  any size, and the window isn't charged to `decoderMemory`).
- Benchmarks: the extraction targets' names (UUID, path) made before `startMeasurement()`; sdk-shaped's `maxDuration`
  10 → 5 s.

| Row (p50) | Mallocs before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| Extract-sdk-shaped | 1,414 | 1,092 | 9.471 G | 9.672 G |
| Extract-solid-off-1000files | 820 | 779 | 1.204 G | 1.199 G |
| Extract-solid-off-4000files | 822 | 782 | 4.752 G | 4.685 G |
| Extract-solid-on-1000files | 613 | 599 | 1.096 G | 1.099 G |
| Extract-solid-on-4000files | 620 | 605 | 4.289 G | 4.257 G |
| Open-1000files / 4000files | 45 / 45 | 45 / 45 | 3.639 M / 14 M | same |
| Verify-copy | 113 | 36 | 2.726 M | 2.466 M |
| Verify-lzma2-nonsolid | 129 | 56 | 151 M | 151 M |
| Verify-aes, bzip2, deflate(64), lzma, lzma2, ppmd | 15–20 | 11–16 (−4 each) | | ±0% |
| Verify-filter-arm64, bcj, bcj2, delta4 | 17–31 | 16–30 (−1 each) | | ±0% |
| Verify-lzma2-blocks | 12 | 12 | 452 M | 452 M |

Syscalls (process totals) didn't move beyond their run-to-run spread: solid-on-1000 read 4,543 before, 5,387 after,
and 5,331 in `sweep-after`; sdk-shaped 34 K both. sdk-shaped's +2.1% instructions is within its row's spread across
runs (file-system work); judge it in the quiet-machine timing. The verify rows' fewer workers need a quiet timing too
(Verify-copy and lzma2-nonsolid: 22 workers → 1 + their MiB, about 6, for 5 MB).

## 2026-12-22: volumes, and the forks' Zstandard, Brotli, and LZ4 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load: counts are the firm numbers)

**Volumes** (`NAME.7z.001`, …) open from any of their files. The archive's bytes are Disk's `MappedParts`; pack streams are
read in place, and around each volume's end `StreamInput.fill()` gathers 128 KiB, twice the largest unit a decoder needs
whole. The LZMA2 block scan reads a chunk header a cut goes through on its own. A missing volume is named (the first, or the
one after the last found, since the signature header says how long the archive is). A file that's a whole archive is opened
as itself, whatever its number. The search for volumes starts only when the opened file isn't one, so other archives cost
nothing more.

**The added coders** (`04F71101`, `04F71102`, `04F71104`), as 7-Zip-zstd 26.05-v1.5.7-R1 writes them (built from source and
run as a tool; its LGPL source wasn't read), measured:

| Coder | Properties | Pack stream |
|---|---|---|
| Zstandard | `01 05 LEVEL 00 00` | One plain frame, at 1 and 4 threads, no content size |
| Brotli | `01 00 LEVEL` | Chunks: `50 2A 4D 18`, 8 (u32), packed size (u32), `BR`, output in 64 KiB units rounded up (u16), then a Brotli stream of its own; 3 MiB of output each at the default level, 9 and 11 MiB at levels 9 and 11 |
| LZ4 | `01 0A LEVEL 00 00` | Frames of 4 MiB with their size and checksum; with several threads each after `50 2A 4D 18`, 4 (u32), packed size (u32) |

py7zr 1.0.0 writes Brotli as one bare stream, which 7-Zip-zstd fails on; both are read. `7zz` 26.06 and `unar` 1.10.7 read
none of the three. Brotli's "large windows" (`-m0=brotli:long=…`) are refused by name; 7-Zip-zstd writes them and fails to
read them back. LZ5 and Lizard stay `unsupportedMethod`.

Brotli's and LZ4's chunks decode in parallel, a run each from 3 MiB up; Brotli's only when all but the last state the same
size and the last rounds to what's left, since the statements are rounded. Zstandard is one frame, so one decoder. Its
window is charged by class (8 MiB, 128 MiB, 2 GiB: the least its first frame fits, read through 7zAES's first block too,
the largest behind a filter), never more than the output, and that's the decoder's limit.

100 MB of text in one folder (`native7z-zstd`'s `large-*`), tested; ours in one process, the least of 5, theirs a process:

| | Threads | Ours: instructions, cycles | 7-Zip-zstd: instructions, cycles |
|---|--:|--:|--:|
| Zstandard | 1 | 1,398 M, **264 M** | 1,468 M, 336 M |
| Brotli | 1 | 3,158 M, **802 M** | 2,417 M, 838 M |
| Brotli | 32 | 3,180 M, **867 M** | 2,530 M, 989 M |
| LZ4 | 1 | 589 M, **135 M** | 602 M, 256 M |
| LZ4 | 32 | 590 M, **139 M** | 666 M, 303 M |

Brotli takes 31% more instructions than 7-Zip-zstd's decoder and 4% fewer cycles: the narrowest win. Decoding its chunks
straight into a 3 MiB buffer when verifying, without the window, saved 0.6% and isn't done.

Volumes, 100 MB each (nine parts, no part a multiple of the page), extracted by one worker:

| | Whole: instructions, cycles | Nine parts | `7zz` 26.06 `-mmt=1` on the parts | `unar` |
|---|--:|--:|--:|--:|
| LZMA2 | 586 M, 197 M | 585 M, 196 M | 786 M, 302 M | 1,200 M, 406 M |
| Stored | 82.9 M, 42.1 M | 84.0 M, 42.6 M | 198 M, 114 M | 513 M, 161 M |

One file, before and after (instructions, one worker): opening 1,000 and 4,000 entries +0.05% and +0.01%; verifying
`copy` −0.3%, `lzma2-blocks` 0.0%, `filter-bcj2` 0.0%, `aes-copy` −0.1%, 1,000 folders +0.06%; extracting 1,000 files −0.2%
to −0.3%.

Mallocs: every threshold as it was. New rows: `Extract-{zstd,brotli,lz4}-1000files` 326, 331, 330 (LZMA2 on the same files: 332; how many writers start moves them by ten; `-8P2E` 186, 190, 189);
`Extract-split-solid-{off,on}-1000files` 497, 332 against 487, 332 for one file. Verifying a folder in runs no longer makes an
array a run: `Verify-large-brotli-1-decoder` 76 → 40, `-lz4-` 63 → 35.

Tests: every cut of the small archives in two (bulk; every fifth to forty-first in the fast set), every fixture in parts of
4,096, 70,001, and 200,000 bytes (bulk), parts of 1 to 100 bytes, 1,171 volumes of a byte, volumes missing, swapped, and
short; the new coders against 7-Zip-zstd's trees, chunk headers that lie, wrong passwords, small pools, subsets.

## Open

- Times on an idle machine, and Archive Utility on the same archives.
- The SDK-shaped row's 10 K mallocs (about 1.6 per item, where the small-file rows have none per entry): attribute them.
- Whole-buffer decoding of LZMA2 blocks straight into chunks would save the window's copy (raw LZMA2 is in, 2026-12-10).
- Malloc thresholds per machine, or scaled by the workers (the extraction rows' values are an M3 Ultra's, with 24
  writers; 2026-12-11 sweep).
- PPMd at 1.26x 7-Zip's instructions; raw LZMA's streaming decoder at 1.3x on random bytes (BytesCompression's).
- Large files are written through Disk's streamed writes, not `beginLargeFile` pieces: a piece source has no way to
  fail its file after the last piece (the CRC), which a whole-file job's `write` has.
- The pool's reservation order has no test that fails without it (the race needs a preemption between a worker's claim
  and its reservation).

## Malloc/syscall round total (2026-12-11; `sweep-after` → `round-after`, quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Phase B above plus Disk's allocation-free lane jobs and writer clamp, BytesCompression's LZMA window floor, Bytes'
`RawStorage` and waiter queues.

| Row | sweep-after mallocs | round-after mallocs |
|---|---:|---:|
| Extract-sdk-shaped | 2,865 | 1,088 |
| Extract-solid-off-1000files / 4000files | 1,067 / 1,631 | 779 / 782 |
| Extract-solid-on-1000files / 4000files | 817 / 1,386 | 599 / 605 |
| Verify-copy | 172 | 41 |
| Verify-lzma2-nonsolid | 186 | 56 |
| Verify-lzma, lzma2, deflate, bzip2, ppmd | 17–20 | 11–13 |
| Verify-filter-arm64 / bcj / bcj2 / delta4 | 21 / 21 / 37 / 22 | 16 / 16 / 30 / 17 |
| Open-1000files / 4000files | 45 | 45 |

Thresholds re-taken (tolerances ±32/±64 kept): sdk-shaped 2,922 → 1,102, solid-off 1,080/1,645 → 781/784, solid-on
821/1,388 → 601/609. Syscalls moved within their run-to-run spread (sdk-shaped 32 K → 34 K; this row varied ~18%
between runs). One real-time delay remains in the tests (`DuplicateTests.swift:89`, 60 ms in `beforeWrite`): a gate on
Disk's `onJobWait` deadlocks where the planner drops or refuses the later duplicate with no event; it needs Disk to
report each planning decision. Fast tests 54 pass, bulk 7.

## Parallel cycles per instruction (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The check NativeRar's verification needed (`NativeRar/RESULTS.md`, "Parallel verification's contended reference
counts"): one process looping, `/usr/bin/time -l`, one decoder and writer against the defaults.

| Archive, work (rounds) | Threads | Wall | User | Sys | Instructions | Cycles | Cycles/instruction |
|---|---|---|---|---|---|---|---|
| bench-4000-solid-off, verify (200) | 1 | 13.68 s | 13.59 s | 0.07 s | 152.2 G | 49.7 G | 0.326 |
| | default | 2.20 s | 14.68 s | 0.09 s | 152.6 G | 53.2 G | 0.348 |
| many-nonsolid, verify (50) | 1 | 2.54 s | 2.52 s | 0.01 s | 28.4 G | 9.2 G | 0.325 |
| | default | 0.52 s | 2.69 s | 0.01 s | 28.5 G | 9.8 G | 0.342 |
| vtk (one solid folder), verify (8) | 1 | 5.04 s | 5.00 s | 0.03 s | 59.8 G | 18.4 G | 0.307 |
| | default | 5.02 s | 4.98 s | 0.03 s | 59.8 G | 18.2 G | 0.305 |
| sdk, verify (20) | 1 | 4.59 s | 4.53 s | 0.05 s | 48.6 G | 16.7 G | 0.344 |
| | default | 4.55 s | 4.49 s | 0.05 s | 48.6 G | 16.6 G | 0.341 |
| bench-4000-solid-off, extract (3) | 1 | 0.93 s | 0.23 s | 0.67 s | 10.5 G | 3.3 G | 0.314 |
| | default | 0.31 s | 0.26 s | 1.25 s | 10.9 G | 5.4 G | 0.494 |
| sdk, extract (3) | 1 | 1.42 s | 0.74 s | 1.33 s | 24.0 G | 7.5 G | 0.314 |
| | default | 0.85 s | 0.77 s | 2.38 s | 26.1 G | 11.3 G | 0.433 |

Verification is within 7% of one thread. Extraction's extra cycles are the kernel's (sys time doubles with the
writers: APFS creating files in parallel); user time grows 4–13%. Stacks from `sample` on the parallel verification
found one per-folder copy of a reference-holding struct, `let database = archive.database` in `FolderDecoder.start`
(it retains each of the database's arrays: 3% of samples). Reading it in place didn't remove the copy (next section);
that change is reverted.

## Verification's workers: one per 256 KiB tried and declined (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Parallel verification of `bench-4000-solid-off.7z` used 6.7 of 24 cores. That archive has 40 folders (4,000 files,
8.2 MB decoded), `many-nonsolid` 30 (3,000 files, 6.2 MB). The workers were `min(decoders, folders, 1 + bytes >> 20)`:
8 and 6. `Tools/syscalls --summary` found nothing contended (per verification 18 `workq_kernreturn`, 7 ulock calls:
claims and the budget aren't the limit), and nothing runs serially around the workers. One worker per 256 KiB
(32 and 24 here, so 24) was measured below and declined: the cap stays one per MiB.

Against 7-Zip first (`Tools/compare-runs --rounds 2`, release `unwrap -t`, one process each; both under 0.1 s, so
cycles say more than wall):

| Archive | unwrap 1 thread | 7zz `-mmt1` | unwrap | 7zz |
|---|---|---|---|---|
| bench-4000-solid-off | 0.07 s, 836 M instr, 272 M cycles | 0.07 s, 679 M, 284 M | 0.02 s, 838 M, 294 M | 0.07 s, 691 M, 286 M |
| many-nonsolid | 0.05 s, 642 M, 209 M | 0.06 s, 525 M, 218 M | 0.02 s, 643 M, 225 M | 0.06 s, 533 M, 221 M |

(Before the cap change: our single thread beats 7zz's in cycles, 4%, with 23% more instructions; our parallel is
3.5× faster in wall time, 7zz verifies these on one thread.)

200 verifications in one process (a driver opening once), before → after:

| Archive | Wall | CPU | Instructions | Cycles | Cycles/instruction |
|---|---|---|---|---|---|
| bench-4000-solid-off | 1.99 → 1.04 s | 14.2 → 20.4 s | 146.1 → 146.5 G | 51.0 → 72.0 G | 0.349 → 0.492 |
| many-nonsolid | 1.74 → 0.67 s | 10.3 → 15.1 s | 108.7 → 109.1 G | 37.4 → 53.1 G | 0.344 → 0.487 |

System calls for 50 verifications of bench-4000-solid-off: 4,356 → 14,930 (each verification starts 24 workers, not 8).
One thread: 13.0 s, 47.5 G cycles, CPI 0.326.

Wall time halves (−48%, −61%), at 44–47% more CPU: three times the workers, each making its coders, window, and
buffer, and the per-folder `Database` copy contended by 24 workers rather than 8: `sample` stacks put `swift_retain`/`swift_release` from `SevenZipVerifier.verify` (the
inlined `FolderDecoder.start`) at 7–9% of samples. Every way tried to read `archive.database` without copying it
failed: reading fields in place (`archive.database.coders[i]`), a `borrowing Database` parameter
(`wire(index, database: archive.database)` still emits `outlined init with copy of Database` at the call), a `_read`
accessor, and an `unsafeAddress` accessor over storage at a fixed address. All are reverted. What should work: no
`Database` value crossing a call on the hot path (the hot arrays as top-level `let`s of `ArchiveStorage`, as NativeRar's
`files` and `mappings`, or `Database` `~Copyable`). Swift copying a class's `let` struct for a `borrowing` argument
may be worth a compiler report.

Declined: halving a 10 ms verification to 5 ms isn't worth 44–47% more CPU and 3.4× the system calls, and our parallel
already beats 7zz's 3.5×. Most of the extra is per-worker setup (coders, window, a 1 MiB buffer for as little as
256 KiB of work). Revisit if worker setup becomes cheap (shared coders, smaller buffers for small folders) or the
`Database` copy goes away.

## One key derivation for parallel folders (2026-12-13, M3 Ultra, Swift 6.4.4; baselines `keycache-old` → `keycache-new`)

The key cache checked, derived outside its lock, then stored: workers starting together on folders that share a salt
each derived the same 2^19-round key. It's now BytesCrypto's `KeyDerivationCache` (NativeRar's design, shared): the
first caller derives, the others wait for it; the keys kept are wiped when dropped or when the archive goes. The new
fixture `aes-data-nonsolid` (a folder per file, the header plain; `aes-nonsolid`'s encrypted header derives the key
before any worker starts, which hid this) shows it: `ExtractionTests/oneDerivationForTheFolders` (8 writers, one
derivation) and the benchmark `Verify-aes-data-nonsolid-open` (opened and verified per iteration, the derivation
included):

| Metric | Before | After |
|---|---|---|
| Instructions | 328 M | 191 M (−42%) |
| CPU | 38 ms | 16 ms (−58%) |
| Wall | 16 ms | 15 ms |

The wall barely moves (one derivation is on the critical path either way, and the load average was 11 from other
work): what's saved is the other workers' CPU.

## Verification splits a folder of LZMA2 blocks (2026-12-18; Apple M3 Ultra 24P+8E, macOS 27.3, Xcode 27.3)

`unwrap -t big.7z` took 7.48 s on one thread against `7zz t`'s 0.56 s: verification decoded each folder on one worker,
and big.7z is one folder (LZMA2:18, 4.8 GB out) of many blocks, which extraction already split into segments.
Verification now cuts such a folder into the same runs (`ExtractionLayout.lzma2Runs`, factored out of extraction's
planning: blocks merged to `minimumSegment`, 16 MiB), decodes them in parallel with a raw LZMA2 decoder, keeps each
run's CRC of every entry's bytes in it, and folds an entry's pieces with Bytes' `CRC32.combine`. Whole folders check
their entries directly, as before.

| `big.7z` | Wall | User |
|---|---:|---:|
| `unwrap -t` before | 7.48 s | 7.47 s |
| `unwrap -t` now (SwiftPM build, 3 runs) | 0.36–0.62 s | 8.41–8.62 s |
| `7zz t` | 0.55–0.59 s | 8.57 s |

Same CPU, 12–20× less wall. `sdk.7z` (one block) is unchanged at 0.22 s, as is `7zz t`.

What a split folder reports differs in one way: a run that fails to decode fails only the entries with bytes in it,
and the runs after it are still checked; a whole folder fails every entry from the failing one on. Extraction already
behaved this way per segment.

Tests: `CraftedTests.verificationCombinesRuns` (stored LZMA2 chunks of 300, 200, 250, 150 bytes; entries across runs,
one across three; a wrong CRC; an undecodable chunk with intact sizes; an empty first entry with a wrong CRC; one run
per block, two blocks a run, and the whole folder; one worker and three), and `verifiesEveryFixture` with a run per
block on `lzma2-blocks`, `solid-blocks` and `lzma2`. The test failed with the combined length off by one byte. Review
found the empty first entry unchecked in split folders (no run holds it); fixed: the merge covers every entry of the
folder.

## 2026-12-22: cold archives (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (145.7 MB of Silesia files as one entry; Disk's shared read-ahead, `Disk/RESULTS.md`, same date):

| Archive | Command | Cold | Warm |
|---|---|---:|---:|
| Stored | expand | 261 → 43 (−83%) | 32 → 32 |
| | test | 172 → 30 (−83%) | 22 → 23 |
| Stored, 7 volumes | expand | 271 → 44 (−84%) | 37 → 37 |
| Deflate | expand | 250 → 150 (−40%) | 148 → 143 |
| Zstandard | expand | 197 → 96 (−51%) | 94 → 94 |
| | test | 141 → 102 (−27%) | 93 → 93 |
| LZ4, decoded in parallel | expand | 47 → 36 (−24%) | 30 → 31 |
| | test | 30 → 22 (−26%) | 12 → 12 |
| LZMA2 | expand | 908 → 867 (−4%) | 839 → 819 |
| The SDK (5,933 files, one stream) | expand | 264 → 256 (−3%) | 250 → 247 |

- `StreamInput.consume` compares one integer (where there's more to ask for) before each piece; the asking is out of line. The
  2026-12-11 attempt asked `ReadAhead` itself there (+0.8% to +3.6% instructions).
- The walk over an LZMA2 stream's chunk headers, before anything is decoded, reads ahead too, its first 256 MiB: cold, it
  stopped at a fault every chunk, one after another.
- LZMA gains little, as measured then (it decodes slower than the pages come).

## 2026-12-22: one closure for every worker (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

Limits lowered to what the shared worker closure leaves (`Disk/RESULTS.md`, same date).

Extract-sdk-shaped 776 → 685; solid-off 518, 523 → 487, 493; solid-on 363, 368 → 332, 340; the `-8P2E` rows −11 or −12.

## 2026-12-21, night: below 2026-11-29's counts at the same cores (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

As NativeAEA's rows of the same date: `-8P2E` sizes the workers for 8 performance and 2 efficiency cores.

| Row | 2026-11-29 | `-8P2E` | This Mac's 24P+8E: this morning, now |
|---|--:|--:|--:|
| Extract-solid-off (1,000 and 4,000 files) | 290, 291 | **232, 235** | 542, 546, **518, 523** |
| Extract-solid-on (1,000 and 4,000 files) | 258, 264 | **204, 209** | 386, 392, **363, 368** |
| Extract-sdk-shaped | 872 | – | 859, **776** |

## 2026-12-21: writers started as files need them (Apple M3 Ultra 24P+8E, macOS 27.3.1, Swift 6.4.4; mallocs per extraction)

Disk's change (`Disk/RESULTS.md`, 2026-12-21). Thresholds lowered:

| Row | Before | After |
|---|--:|--:|
| Extract-solid-off (1,000 and 4,000 files) | 781, 784 | **542, 546** |
| Extract-solid-on (1,000 and 4,000 files) | 601, 609 | **386, 392** |
| Extract-sdk-shaped | 1,102 | **859** |
