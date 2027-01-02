# NativeAEA performance log

M3 Ultra (24 performance and 8 efficiency cores), macOS 27.2, Swift 6.4.4, internal SSD, warm cache. Input: Xcode
27.3 beta 2 (`Xcode_27.3_beta_2.aea`, 2.17 GB; 10.46 GB of Apple Archive stream in 624 xz segments of 16 MiB; 167,541
entries). The format is in [FORMAT.md](FORMAT.md). Package benchmarks: baselines `aea-1` (Compression's decoder)
and `aea-2` (both decoders, the synthetic archive and Xcode's: `NATIVEAEA_ARCHIVE=…/Xcode_27.3_beta_2.aea`); the
synthetic archive is `Tools/test-data fetch nativeaea-synthetic`. The 2026-11-19 section compares these numbers with an
M1 Max's (baseline `m1max`).

## 2027-01-01, evening: each walker in the program once (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3 to 7)

The walkers were generic over their source and their sink, and came in up to 13 versions each, 1.9 MB of `unwrap`. Now the source is `any ChunkSource`, and they're called as `any StreamWalker` (`ARCHITECTURE.md`, §2). `entry(_:header:buffer:)`, which never waited, isn't `async` any more. `unwrap` went from 11,496,608 to 9,426,800 bytes.

50,000 empty files (50,500 entries), `unwrap` on one decoder, the least of 15 runs in turn: nothing but headers, so the most that this could cost.

| | `test`: instructions | cycles | `list`: instructions | cycles |
|---|---:|---:|---:|---:|
| tar | −4.5% | −2.9% | −4.4% | −5.7% |
| cpio | −10.6% | −8.4% | −6.6% | −6.0% |
| Apple Archive | −6.4% | −2.7% | −5.6% | −4.5% |
| `ar` | −10.9% | −6.1% | −7.8% | −7.0% |
| RPM | −8.4% | −4.5% | −8.6% | −7.5% |

| Extracted, in turn with 1.7.0's | Seconds, the least | G cycles | G instructions |
|---|---:|---:|---:|
| Xcode 27.3 RC `.aea` (3 rounds) | 6.57 → 6.30 | 351 → 351 | 896 → 894 |
| Xcode 27.3 RC `.xip` (3) | 9.14 → 9.05 | 491 → 492 | 1,310 → 1,310 |
| The SDK tree, tar, cpio, `.aar`, ZIP (15) | 0.202 to 0.223 → 0.207 to 0.226 | 3.30 to 3.50 → 3.28 to 3.58 | within 0.4% |

- **The benchmarks** (baselines `walkers-old`, `walkers-new`, on one core): cycles −1.5 to +1.3%, and the same allocations in every row but `SDK-cpgz-serial`, which has one fewer (199). All 81 thresholds hold. (One, `CompressedFile-bz2-32MiB-serial`, went over once beside another package's run, 69 allocations for 66; alone it has 56 to 63, before this change too.)
- **Apple Archive's walker is still specialized for its sinks**, 23 KB: shared as well, its entries took 5 cycles more of 190.
- **What was tried and dropped**: every walker specialized for its sink only, 10.05 MB, and about as fast as shared ones with a plain `entry`; parsing an Apple Archive header in place, and keeping four fields of it instead of all: fewer instructions, the same cycles.
- **The same results**: 298 archives in every format that the walkers read extract, list, and test the same as with 1.7.0, 80 refused ones included. 296 tests here, 292 in NativeArchives. `codegen-gates.tsv` fails when a walker is copied again.

## 2027-01-01: Xcode's `.aea` extracted faster than by xaea (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 to 25, others building)

Xcode 27.3 RC, 167,542 items, five rounds in turn, each into an empty folder after `sync` and two seconds (`turns`), medians (the least). CPU time in user code and the kernel, the program's own memory:

| | Seconds | CPU, user and kernel | Memory | G instructions |
|---|---:|---:|---:|---:|
| Unwrap 1.6.0 | 9.22 (8.75) | 77.9, 32.0 | 1,239 MiB | 927 |
| **Now** | **7.20** (6.63) | 76.1, 27.0 | 1,730 | 879 |
| 1.6.0, `--no-quarantine` | 8.03 (7.61) | 77.0, 26.9 | 1,241 | 895 |
| **Now, `--no-quarantine`** | **6.06** (5.96) | 75.9, 23.2 | 1,638 | 848 |
| Now, `--no-quarantine --disk-compression lz4` | 6.28 (5.84) | 60.5, 24.1 | 1,795 | 683 |
| xaea 0.3.2 | 6.89 (6.36) | 75.5, 24.7 | 4,918 | 829 |

**With nothing else running** (load 2, the final code, three rounds in turn): 1.6.0 9.03 s (8.47), now **6.98** (6.38), now with `--no-quarantine` **5.49** (5.45), xaea 6.16 (5.96).

xaea marks nothing as quarantined, so our rows without it stand against its: 11 to 12% faster, in a third of the memory. In the 31 runs of this night on a less quiet Mac both moved between 5.7 and 11 s; only versions in turn say anything.

- **What changed** is in `../Disk/RESULTS.md` (2027-01-01): no compression that saves no block (1.3 s), writers that don't wait for small files (0.6 to 1.0), folders marked by the lanes (0.5 to 0.7).
- **xaea's source** (MIT, Rust) has the same rule about blocks (a file of one block is compressed only into an attribute of 128 bytes, else left plain), four to six files made at a time, a cache of chunks it has compressed, and decoders that run ahead of the small files as ours do now: up to 160 segments of 16 MiB wait decoded, which is its memory. Ours wait as they'll be stored, a quarter of the size. It writes neither dates nor a quarantine.
- **Dates**: Xcode's `.aea` has none (no `MTM` in its entries), so not keeping them gains nothing here. It gains up to a tenth on archives of many small files that have them.
- **LZ4 on the disk** (`decmpfs` types 15 and 16, macOS 27): a fifth less CPU time, no time here, since the file system is what's waited for. A choice for Macs with few cores (`unwrap --disk-compression lz4`, the app's Compression settings); older systems can't read such files, and they're 24 to 25% larger than LZBITMAP's.
- **Every way of storing it**, CPU time (user and kernel) and space: uncompressed 73 s and 10.7 GB, LZ4 82 and 5.0, LZBITMAP 96 and 4.3, LZFSE 120 and 4.0, zlib 136 and 3.9.
- **The decode window and the writers stay as they were**: 16 or 32 segments beside the decoders' for 8, medians 7.47 and 9.23 s for 6.79; 32 writers for 24, 7.93.
- **The quarantine costs a second**, 4 µs a file in APFS. Making each file as a clone of an empty one that has the mark takes 43 µs a file for 26: no.

Checked: every attribute, link, mode, and byte the same as 1.6.0's tree, and `codesign --deep --strict` of the extracted Xcode valid. 60,687 files are compressed for 125,890, in 2% fewer blocks.

## 2026-12-30, evening: segments waiting, by the width (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

`unwrap test` of Xcode 27.3 RC, best of the rounds, by the buffers beside the decoders' own (32 decoders):

| Extra buffers | `.aea` | `.xip` |
|---:|---:|---:|
| 32 | 1.876 s | 1.636 s |
| 64 (2 a decoder) | 1.90–1.93 | 1.546 |
| 96 (3) | **1.76–1.79** | 1.535 |
| 128 (4) | 1.85 | 1.547 |
| Unwrap 1.5.0 | 1.89 | 1.603 |

The second `.aea` (beta 2) agrees: 1.96 s with 64, 1.87 with 96. So 2 a decoder, which this morning's section chose with 10 cores, costs an `.aea` 7% on 32, and an `.xip` nothing. **Segments of an `.aea` get 3 a decoder
where there are more than 16; everything else keeps 2** (`resolvedExtraBuffers(held:decoders:ofSegments:)`). Now: `.aea` 1.760 s with a peak of 2,075 MiB (1.5.0: 1.892 s), `.xip` 1.533 s with 1,567 MiB (1.5.0: 2,234 MiB).

## 2026-12-30: fewer segments waiting (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, quiet)

`unwrap test` of Xcode 27.3 beta 2, medians of two series of 5 or 7 runs in turn (both where there are two numbers), by the segments that may be decoded ahead of the one the reader waits for. The largest of the next ones are claimed first since 2026-12-29. Memory is the footprint: the mapped archive doesn't count.

| Segments ahead | `.aea` | `.xip` |
|---:|---:|---:|
| 10 (1 a decoder) | 7.12, 7.09 s, 358 MB | 6.13, 6.05 s, 362 MB |
| 16 (15 for the `.xip`) | 7.06 s, 459 MB | 5.93 s, 446 MB |
| **20 (2 a decoder, the default now)** | 6.96, 6.94 s, 526 MB | 5.98, 5.91 s, 530 MB |
| 30 (3 a decoder, the default until now) | 6.93, 6.95 s, 694 MB | 5.95 s, 698 MB |
| 30, claimed in order (before 2026-12-29) | 7.10 s, 694 MB | 5.97 s, 770 MB |

Runs of one setting differ by up to 3%. So: 2 a decoder, a quarter less memory in the same time. On 32 cores only a simulation says so (64 in the new order as good as 96 in the old one): to be measured on the M3 Ultra. Extracting the `.aea`: 23.2 s and 599 MB; `aa extract` 47.4 s and 497 MB.

## 2026-12-29: a large XAR member, a gzip, and packages' payloads on several cores (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5 to 20)

`.gz`, `.tar.gz`, `.cpgz`, `.deb` and packages' payloads get it through `ParallelStreamSource.make`: `unwrap test` of 212 MB as `.tar.gz` 0.237 → 0.108 s, `.deb` 0.230 → 0.087 s. A XAR member of 4 MB and more goes through `XARLanes`: `test` 0.338 → 0.139 s, `extract` 0.384 → 0.184 s, with the
checks in the order they had (the stored bytes' checksum before anything is decoded). The table with memory and the other formats: `../BytesCompression/RESULTS.md`.

**A gzip stream on nine tasks costs about 40 mallocs more than on one**, whatever its size: two for each task's buffer, one for each task, and the engine's (53 until the buffers' memory became one allocation). `XARArchive-verify-4000files` is at its 3 again, and with all cores at 63 of 66: the check has its two ways in
functions of their own, since what's in a suspending function's frame is allocated for every task.

**So the limits of one task and of several are apart now** (`MeasuredCores`; why and how to read them: `Tools/README.md`, Benchmarks). p90 of two processes; "per core" is the slope from 16, 24 and 32 described cores against this Mac's 10:

| Row | `-serial` | 8P+2E | This Mac | Per core more | Limit before |
|---|--:|--:|--:|--:|--:|
| `CompressedFile-gz-32MiB` | 61 | 104 | 103 | 0 | 62 |
| `CompressedFile-bz2-32MiB` | 63 | 114 | 115 | 4 | 204 |
| `CompressedFile-xz-32MiB`, `zst` | 60, 63 | 67, 66 | 65, 66 | 0 | 67, 65 |
| `StreamArchive-tar-4000files` | 117 | 195 | 193 | 11 | 316 |
| `SDK-aar` | 249 | 395 | 394 | 13 | 488 |
| `SDK-tar-gz` | 268 | 407 | 409 | 13 | 456 |
| `XARArchive-extract-4000files` | 113 | 213 | 213 | 17 | 398 |
| `Package-deb-10000files` | 138 | 251 | | | 212 |

"Limit before" is the M3 Ultra's 32 cores', or for gzip and deb that of code that decoded with one task. `Package-*` say `-8P2E` now, which they always described. Raised with this: the `-8P2E` rows of `CompressedFile-gz-*` (64 → 103, 63 → 99), `Package-{deb,rpm4,rpm6}-10000files` (212 → 251, 192 → 231, 211 → 243), all of it the parallel decoding, and of `SDK-*` (333 → 391, 292 → 334, 299 → 407) and `StreamArchive-tar-*` (173 → 184, 183 → 195), of which all but about 40 were over their limits on this
Mac before the parallel decoding too (below). Both parallel rows of each have 10 more room than one core's, for the tasks that don't get to start on a busy Mac.

**`XARExtractionOptions.decoders`**: `unwrap extract --decoders 1` on a XAR gave a large member every core all the same, and the archive layer didn't pass on the machine it was told of.

## 2026-12-26: which limits this Mac exceeds (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Mallocs at p90, over limits recorded on the M3 Ultra. The committed sources (08389e8) exceed them as much on this Mac, and Disk's four lanes instead of two add 2 to 9, so nothing was raised:

| Row | Limit | Committed | Now, 2 lanes | Now, 4 lanes |
|---|--:|--:|--:|--:|
| `SDK-aar-8P2E` | 333 | 388 | 380 | 389 |
| `SDK-tar-gz-8P2E` | 299 | 352 | 353 | 355 |
| `StreamArchive-tar-1000files-8P2E` | 173 | 182 | 178 | 181 |
| NativeArchives' `Package-gzip` | 163 | 179 | | 178 |
| NativeArchives' `Package-latest-12` | 162 | 177 | | 176 |

`-8P2E` describes only the cores, so a row's count still follows the machine it runs on.

Again in the evening, with the extended attributes set by the writers, committed against current in turn: 384 and 393, 355 and 358, 182 and 182; `StreamArchive-tar-4000files-8P2E` (limit 183) 192 and 192.

The suite keeps this Mac's ten cores busy for 90 s (debug), so eight tests went over their minute in full runs (one of them takes 7 s alone): their limits, there to catch a hang, are five minutes now, on threads of their own.

## 2026-12-26: a package's large file at its later names (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

A package stores a file over 8 GB in members of 1 GiB, one after another. Extracted without its first name but with a later hard link to it
(`unwrap extract PACKAGE -- LINK`; only where the first name alone has the data: `pkgbuild` gives it to every name), it lost what followed the first member, and nothing said so: the second walk, which
makes such a file, went by the first member's size. The first walk now notes where a refused file's data ends, so the second knows its size, and progress and the
statistics say it too; it's stored plain, as the first walk stores such a file. `makesALargeFileAtItsLaterNames`: every form of payload, sizes at and around the members' ends, one
and two later names, three storage modes. Without the change it fails wherever there's more than one member (contents, `fileBytes`, `expectedBytes`, `bytes`).

## 2026-12-22: one writer for one file (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 8–47)

A single compressed file's pieces are written in order, each in its turn, and up to 5 writers (a file system lane's count) started to do it: one whenever none waited as
a piece came, so their number followed the disk. Each is 3 mallocs, and two that wait make two queues' rings. With one writer, and Disk's changes of the same date:

| Row, mallocs at p90 | Limit was | Before, quiet | Now, quiet | Now, 60 busy processes | Limit |
|---|--:|--:|--:|--:|--:|
| `CompressedFile-xz-32MiB` | 74 | 79–81 | 64–67 | 64–66 | 67 |
| `CompressedFile-zst-32MiB` | 81 | 80–81 | 64 | | 65 |
| `CompressedFile-gz-32MiB` | 81 | 77 | 60–61 | | 62 |
| `CompressedFile-bz2-32MiB` | 219 | 217–218 | 202 | | 204 |
| `SDK-tar-gz` | 702 | 705 | 450 | 460 | 456 |
| `SDK-aar` | 739 | 740 | 482 | 489–492 | 488 |

28 limits lowered, none raised; every other row equal. Five alternated runs, medians: instructions −0.1 to −0.4%, wall −4.2% (xz), −0.1% (gz), −1.8% (bz2), +2.1% (zst, 13 ms).

## 2026-12-22: sparse files in a tar (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 15–50)

GNU's type `S` and pax's 0.0, 0.1, and 1.0 (the last what macOS's `tar` writes for any file with holes), refused until now. The
`tar-sparse` set: one tree in each form, `gtar`'s and `bsdtar`'s, and 62 archives of one file, most with a map that lies or claims 8 EB. Every file of the tree came out
as it went in from all five archives and two compressed ones; `7zz` reads GNU's map only and writes pax's as the file's bytes. New rows
(eight performance and two efficiency cores described; times under load, so indicative):

| Row | Instructions | Mallocs | System calls | Time |
|---|---:|---:|---:|---:|
| `SparseTar-extract-tree` (15 files, one of 5,000 pieces) | 1.23 G | 162 | 11 K | 144–184 ms |
| `SparseTar-extract-pieces` (a file of 100,000 one-byte pieces, pax 1.0) | 1.26 G | 98 | 106 K | 88–97 ms |
| `SparseTar-extract-pieces-gnu` | 1.29 G | 109 | 106 K | 93–102 ms |
| `SparseTar-read-tree` (93 MB with its zeros) | 9.8 M | 39 | 98 | 1.1 ms |
| `SparseTar-read-pieces` | 72 M | 38 | 8 | 3.5 ms |
| `SparseTar-read-pieces-gnu` | 101 M | 49 | 12 | 4.3 ms |

`/usr/bin/tar` took 1.47 G instructions and 140–220 ms for the tree, 2.84 G and 260–450 ms for the pieces, whole processes, on the
same loaded machine; it leaves APFS to fill the small holes. A piece a job, the first version, took 2.74 G and 9.7 G (`Disk/RESULTS.md`,
same date); setting the size before the pieces, not after, took the one-byte pieces from 2.34 to 1.26 G (no write grows the file). In
turn with `tar` on the tree, whole processes: 160, 170, 160 ms against 190, 130, 150. 85% of ours is `F_PUNCHHOLE`, 5,000 calls that
keep 20 MB of holes `tar` loses; nothing in user space is worth taking out.

Ordinary files: extraction's instructions didn't move past their noise (4,000 files in a tar 4.47 → 4.50 G, a cpio, whose code didn't
change, 4.56 → 4.63; an SDK's `.tar.gz` 9.22 → 8.88). The walk alone (`StreamArchive-verify-tar-4000files`, new): 47.02 → 47.22 M, 49
instructions a file. It was 47.5 until the entry's hand-over to the sink, called from two places now, was inlined again
(`@inline(__always)`).

An entry whose size is in its pax records alone (as some writers do from 8 GiB) can now be read by its location: its header was read without
them, and refused.

## 2026-12-22: cold XARs (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (one member of 145.7 MB; Disk's shared read-ahead, `Disk/RESULTS.md`, same date): stored, expand 566 → 367 cold (−35%),
365 → 369 warm, test 694 → 365 and 361 → 353; gzip, expand 265 → 215 cold (−19%), 222 → 226 warm. The pass over a
member's stored bytes for its archived checksum reads ahead, then the decoding (`XARMemberReader.readAhead`).

## 2026-12-22: XAR verified on every core (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; baselines `check-each-before` → `check-each-after`)

`XARArchive.verify(workers:)` checks a member an item through BytesAsync's `checkEach`, where it checked one after another and
made every member's path as it went (and yielded between them): now a path is made for a failure only. New rows, gzip
members of bsdtar's:

| Row | Instructions | Mallocs | Wall |
|---|--:|--:|--:|
| XARArchive-verify-1000files (one worker) | 42–54 M → 36.8 M | 1,020 → 3 | 5.4–5.9 → 4.0 ms |
| XARArchive-verify-4000files (one worker) | 232–247 M → 165 M | 4,021 → 3 | 24–29 → 19 ms |
| XARArchive-verify-4000files-all-cores | — → 169 M | — → 66 | — → 2.8 ms |

("Before" was built with BytesCompression from earlier the same day, without its gzip padding, RAR, LZX and Brotli changes;
everything else was the same. The mallocs, and the opening rows, don't depend on it.)

`CompressedFile-xz-32MiB` read 79–82 mallocs before and after, interleaved on a busy machine (its threshold is 74 and 4).

## 2026-12-22: Debian and RPM packages, `ar` (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; loaded machine, other builds running: rough times, counts)

New rows (`PackageBenchmarks.swift`, 8P2E, p50; mallocs are the gate, flat in the files):

| Row | Instructions | Mallocs | Wall |
|---|---|---|---|
| deb (gzip) 1,000 / 10,000 files | 1.1 / 11 G | 198 / 212 | 47 / 432 ms |
| RPM v4 (gzip) 1,000 / 10,000 | 1.1 / 11 G | 177 / 194 | 42 / 437 ms |
| RPM v6 (gzip) 1,000 / 10,000 | 1.1 / 11 G | 190 / 205 | 41 / 433 ms |
| `ar` 1,000 / 10,000 members | 1.1 G / — | 150 / 163 | 42 ms / — |
| open deb / rpm4 / rpm6 / ar | 239 / 281 / 277 / 184 K | 19 / 22 / 18 / 3 | 18 / 24 / 24 / 14 µs |

Against other tools, extracting the sdk-shaped tree (6,650 items, 33 MB; `Tools/compare-runs`, 3 rounds, load 9–29):

| Input | unwrap | unwrap, 1 decoder, 1 writer | dpkg-deb -R | rpm2cpio + bsdcpio | bsdtar 3.8 | 7zz (two steps) |
|---|---|---|---|---|---|---|
| `.deb` (xz) | 0.29 s | 0.55 s | 0.70 s | | | 0.73 s (refuses 27 links) |
| `.deb` (zstd) | 0.28 s | 0.55 s | 0.71 s | | | 0.73 s (same) |
| `.rpm` v6 (zstd) | 0.22 s | 0.58 s | | 2.73 s | can't open | |
| `.rpm` v4 (zstd) | 0.26 s | 0.61 s | | 2.73 s | 1.15 s | |

`unwrap`'s trees are `dpkg-deb -R`'s and `rpm2cpio | bsdcpio`'s item for item (6,652 lines of name, type, mode, size,
links, time; contents by `diff -r`).

Thresholds: the existing rows are unchanged. `CompressedFile-xz-32MiB` (threshold 74, tolerance 4) read 79–82 under
load here and 80 on the untouched base tree, so it flutters with load; `SDK-tar-gz` and `SDK-tar-gz-8P2E` each
exceeded once by under 10 and passed on the next runs (`SDK-tar-gz-8P2E` also before the change).

## 2026-12-22: one closure for every worker (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

Limits lowered to what the shared worker closure leaves (`Disk/RESULTS.md`, same date).

SDK-aar 850 → 739 (`-8P2E` 607 → 541), SDK-tar-gz 806 → 702 (558 → 500), SDK-cpgz 811 → 712 (562 → 501); StreamArchive rows −24 to −27 (`-8P2E` −10);
CompressedFile-bz2-32MiB 255 → 219, -bz2-8MiB 138 → 125, -xz-32MiB 79 → 74; XARArchive-extract 420, 425 → 394, 398. CompressedFile-zst-32MiB now stays
within its limit (81): usually 76, 81 with every writer started.

## 2026-12-21, night: below 2026-11-29's counts at the same cores (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

Rows ending in `-8P2E` size their workers for 8 performance and 2 efficiency cores, on any Mac, so their thresholds don't
follow the machine, and compare with the first ones, recorded on 2026-11-29 on a Mac with those cores. Only worker counts
are described: hardware, system, and compiler are this Mac's.

| Row | 2026-11-29 | `-8P2E` | This Mac's 24P+8E: this morning, now |
|---|--:|--:|--:|
| SDK-aar | 656 | **607** | 947, **850** |
| SDK-cpgz, SDK-tar-gz | – | 562, 558 | 895, 892, **811, 806** |
| StreamArchive tar (1,000 and 4,000 files) | 279, 293 | **192, 202** | 376, 389, **339, 352** |
| StreamArchive cpio | 274, 284 | **183, 191** | 369, 376, **331, 338** |
| CompressedFile bz2 (8 and 32 MiB) | 287, 287 | **129, 137** | 154, 377, **138, 255** |
| CompressedFile gz, xz, zst | 139–145 | **72–76** | 78–85, **74–83** |
| XARArchive-extract (1,000 and 4,000 files) | – | – | no threshold until now: **420, 425** |

Disk's changes (`../Disk/RESULTS.md`), the decoders' tasks started the same way, and one here: a single file's writers are
no more than the file system lanes. A writer of a plain file only hands its piece over and waits, and how many of the 24
started followed the disk's stalls (gz and zst at 32 MiB read 97–148 from run to run; now 81–86).

## 2026-12-21, later: writers started as files need them (Disk; M3 Ultra 24P+8E, macOS 27.3.1, loaded machine: mallocs)

Disk's side of the same idea (`../Disk/RESULTS.md`, 2026-12-21), and one slab for a task's async frames. Thresholds
lowered to the new counts:

| Row | Before | After |
|---|--:|--:|
| CompressedFile gz, xz, zst (8 and 32 MiB) | 182–186 | **78–85** |
| CompressedFile-bz2-8MiB, -32MiB | 261, 398 | **154, 377** |
| StreamArchive tar (1,000 and 4,000 files) | 546 | **374** |
| SDK aar, cpgz, tar.gz | 1,255 (aar; threshold 1,229) | **942, 889, 887** |

`SDK-aar`'s drift past its threshold, left open below, is repaid with it.

## 2026-12-21 decoders started as blocks and units arrive (BytesCompressionAsync; M3 Ultra 24P+8E, macOS 27.3, loaded machine: mallocs and instructions)

BytesCompression's `ParallelStreamSource` and `ParallelBlockDecoder`'s framed streams now start a decoder per unit or
block queued, up to `decodeThreads`, rather than all of them up front. The numbers and the design are in
`../BytesCompression/RESULTS.md` ("2026-12-21: #4 second pass").
NativeAEA's sources needed no change. Mallocs per extraction:

| Row (`thresholds`) | Before | After |
|---|--:|--:|
| CompressedFile-bz2-8MiB | 451 (HEAD measured 423) | **311** |
| CompressedFile-bz2-32MiB | 479 | **449** |
| The other CompressedFile rows | 231–237 | within ±3 |

The two bz2 thresholds were re-taken. `SDK-aar` reads 1,255–1,259 against its 1,229 threshold (+2.2%, over the 1%
tolerance) with HEAD's block decoder and stream source as well as the new ones: the drift predates this change (an
indexed stream, untouched by it). That threshold was left for whoever owns the change behind the drift.

`unwrap test` on 60 small `.aea` files (1 MiB, PBZ in segments, 4 blocks each) at 32 decoders: 912 → 883 M
instructions (−3.2%), which is what 2 decoders cost. Compressed segments (indexed): 938 M, unchanged.

## 2026-12-19 peak memory: mapped segments by default, a window of three times the decoders (M3 Ultra 24P+8E, macOS 27.3, `Tools/compare-runs`, 2 interleaved rounds, a lightly loaded machine)

Inspect follow-ups, item 5. The peaks were the configured window,
not a leak: segments in flight (decoders + `extraBuffers`) × 16 MiB, plus each decoder's read buffer for positioned
reads. Two changes:

- **Segments mapped by default on internal volumes** (`AEAReadOptions.input` is optional;
  `resolvedInput(encrypted:mappingCanFault:)`): an unencrypted archive's decoders read the mapping and need no read
  buffer (32 × 16 MiB). Encrypted archives stay on positioned reads (decrypting needs a writable copy either way), and
  so do archives on volumes where a mapping can raise `SIGBUS` (Disk's new `InputFile.mappingCanFault`, one
  `fstatfs`): file systems where a truncated mapping faults (FAT, exFAT; measured 2026-11-23: APFS and HFS+ keep a
  truncated mapping's bytes), network volumes (`MNT_LOCAL` clear), and removable storage (`MNT_REMOVABLE`: external
  disks and disk images, whose removal under a mapping faults where positioned reads throw; the app opens archives
  from anywhere). The 2026-11-22 decision to keep `read` was for that SIGBUS; the volume check answers it without a
  private copy. `unwrap --read-mode` is optional (unset: the archive's choice).
- **Readers that write nothing hold three times the decoders, not four** (`resolvedExtraBuffers(held:)`); `cat` stays
  at twice (NativeArchives' `aeaReadOptions`), an extraction at 8.

Xcode 27.3 RC `.aea` (min wall, peak footprint; `default` the old defaults, `map` the mapping alone, `32:N:map` 32
decoders, N extra buffers, mapped; the measurement agent's sweep, `~/Scratch/aea-memory.noindex/*.tsv`):

| Command | Old default | Mapped | Mapped, 3× (96) | Mapped, 2× (64) |
|---|---|---|---|---|
| `test` | 1.86 s, 3,003 MiB | 1.88 s, 2,587 MiB | 1.87 s, 2,075 MiB | 1.91 s, 1,563 MiB |
| `list` | 1.89 s, 3,034 MiB | 1.88 s, 2,630 MiB | 1.89 s, 2,121 MiB | 1.92 s, 1,607 MiB |
| `cat` Info.plist (2×) | 1.76 s, 2,057 MiB | 1.78 s, 1,616 MiB | | |
| `extract` (8) | 8.03–9.05 s, 1,464–1,477 MiB | 8.20–8.83 s, 1,255–1,258 MiB | | |

Before choosing 3× for every reader, `.xip` verification (where four times was first chosen, 2026-12-05) at four
times against three, 32 decoders, `unwrap test --extra-buffers 128|96`:

| Archive | 4× (128) | 3× (96) |
|---|---|---|
| Xcode 27.2 RC `.xip` | 1.59–1.69 s, 2,739 MiB | 1.57–1.60 s, 2,228 MiB |
| Xcode 27.3 RC `.xip` | 1.59–1.71 s, 2,741 MiB | 1.59–1.60 s, 2,223 MiB |

No slower, 0.5 GiB less: three times for every format.

**Later the same day: the mapping cost extraction 8.5% until each segment was asked for whole.** The full comparison
(`Unwrap/COMPARISONS.md`, 2026-12-19) flagged the `.aea` at +24%, then +10% in a re-run with 8 runs. An A/B on one
binary, `--read-mode read` against the mapped default (`Unwrap/Scripts/compare-cli --old WRAPPER`, 8 runs in two
passes, interleaved; `~/Scratch/aea-readmode.noindex/`): 8.41 ± 0.63 s read, 9.13 ± 0.33 s mapped, +4.2 s CPU, the
same instructions within 1%. The sweep above had 2 rounds and missed it. The archive was warm, so the cost was the
kernel's: 32 decoders faulting through one mapping a page at a time. Two variants against positioned reads (6 runs each,
one experimental build, a temporary environment switch since removed):

| Mapping | Time | CPU | Peak memory |
|---|---:|---:|---:|
| `.sequential` (as above) | +8.5% | +4.2 s | 1,469 → 1,259 MiB |
| `.random` advice | +7.4% | +1.1 s | 1,494 → 1,256 MiB |
| `.sequential`, `MADV_WILLNEED` over each segment before it's read | +0.7% (σ 0.48 s) | −0.6 s | 1,443 → 1,254 MiB |

Kept: `AEASegmentStage.storedBytes(of:)` asks for the segment (`MappedFile.willNeed`, one `madvise` per segment, 624
for Xcode) before handing it to the decoder. Extraction keeps the 190 MiB saving at the speed of positioned reads.

### What a stopped read still decodes (`unwrap cat`, Xcode 27.3 RC `.aea`, same machine, 3 runs each, release build)

`cat` of one entry costs what decoding ran ahead of the walk, not decoding after the stop. Counted with a temporary
counter (segments started, decoded; removed after): no segment decode starts after `stop` (the engine's `limit` and
the closed pool), decodes in flight finish (no check inside a segment: a 16 MiB xz segment is one `decompressAll`),
and the process exits once they have.

| Entry | Wall | Instructions | Peak footprint | Consumer's segment at stop | Started (= finished) | In flight at stop | Stop → decoders done |
|---|---|---|---|---|---|---|---|
| `…/Accessibility Inspector.app/Contents/Info.plist` (entry 22) | 0.32–0.34 s | 65.1 G | 1,637 MB | 0 | 97 | 28 | 76 ms |
| `Xcode.app/Contents/Info.plist` (entry 155,894 of 167,552) | 1.92–1.97 s | 431–466 G | 1,689–1,694 MB | 478 of 624 | 544–571 | 26–28 | 115–238 ms |

The 97 started for the first entry are the whole window: 32 decoders + 64 extra (`cat`'s 2×) + the consumer's;
segment 0 took 246 ms, so 69 others finished first. For the late entry, the window was 66–93 segments ahead, part of it
the tail claimed largest first (highest index decoded 610–621): that fill state is the 35 G spread between runs.
In flight at the stop is at most one segment per decoder; abandoning those would need a stop polled inside the
decoder (per LZMA2 chunk in BytesCompression's `LZMA2Decoder.decompressAll`, and the engine's `BlockContext` passing
its `limit`): up to 0.24 s of wall and ~14 segments of CPU here, not done (outside NativeAEA). The rest is the window,
which is what makes a whole read fast. Kept: `ContentReadCounter.segmentsDecoded` (`AEAReadOptions.decodeCounter`,
`package`), with `ContentsAtTests.stoppedWalksDecodeAtMostTheirWindow` (16 KiB segments, 2 decoders, 2 extra: a walk
stopped at its first entry decodes at most 2 + 2 + 2 + 1 segments; broken once by not stopping on `.stopWalk`). (Twice was 1.5–2% slower on the `.aea`; 24 decoders,
performance cores only, was 14–17% slower listing and verifying, and within the noise extracting.)

## 2026-12-12 plain XAR (`XARArchive`; baseline `xar`; M3 Ultra 24P+8E, macOS 27.2.1, Xcode 27.3, a lightly loaded machine)

`XARArchive` reads plain `.xar` files (`.pkg` is recognized and refused by NativeArchives). Opening one maps the file,
inflates the TOC, checks the TOC's checksum, and scans the XML into a flat catalog: one arena of names and digests, and
32-bit offsets. Extraction plans every member and hands each file to a writer, which decodes its data and checks its
checksums. The benchmarks use bsdtar's `--format xar` (gzip) of the StreamArchive trees, so XAR can be read beside
tar and cpio:

| Row | Instructions | Mallocs | Wall | CPU | Peak resident |
|---|---:|---:|---:|---:|---:|
| XARArchive-open-1000files | 35 M | 38 | 1.68 ms | | |
| XARArchive-open-4000files | 137 M | 42 | 6.72 ms | | |
| XARArchive-extract-1000files | 1.02 G | 693 | 22 ms | 112 ms | 23 MB |
| XARArchive-extract-4000files | 4.09 G | 699 | 87 ms | 452 ms | 39 MB |
| StreamArchive-tar-1000files (`round-after`) | 0.97 G | 547 | 20 ms | 96 ms | 20 MB |
| StreamArchive-tar-4000files (`round-after`) | 3.84 G | 558 | 75 ms | 372 ms | 38 MB |

- **Opening is allocation-free per member.** It first ran 2,060/8,064 mallocs, because each member's times went through a
  `String`. Now times are parsed from the TOC's bytes (`xar-initial` → `xar-spantime`). That cut mallocs 98–99.5% and
  instructions 5–7%; what remains is the catalog's arrays growing. Gates: `mallocCountTotal` p90 ±6 on all four rows.
- **Extraction allocates per writer, not per member**, like tar (693 vs 547, flat from 1,000 to 4,000 files). It
  costs ~6% more instructions than tar: each member has its own zlib stream and two SHA-1s.

Against the system tools (`Tools/compare-runs`, 3 rounds). The fixture is 1,161 files, 223 MB: this repository's
Swift, Markdown and JSON sources, plus the Silesia corpus. It was packed by Apple's `xar -cf` (gzip, 73.6 MB) and
bsdtar's `--format xar --options xar:compression=xz` (54.8 MB). Each tool extracted into a fresh folder.
`unwrap -d` is NativeArchives' CLI (release):

| Command | Wall min | CPU | Instructions | Cycles | Peak memory |
|---|---:|---:|---:|---:|---:|
| `unwrap -d`, Apple's gzip | 0.140 s | 0.550 s | 3.64 G | 2.01 G | 39.2 MiB |
| `xar -xf` (1.8dev), Apple's gzip | 0.600 s | 0.580 s | 6.45 G | 2.30 G | 66.3 MiB |
| `bsdtar -xpf` (3.5.3), Apple's gzip | 0.560 s | 0.540 s | 5.60 G | 2.15 G | 3.8 MiB |
| `unwrap -d`, bsdtar's xz | 0.440 s | 1.770 s | 17.7 G | 6.50 G | 151.0 MiB |
| `bsdtar -xpf`, bsdtar's xz | 2.230 s | 2.200 s | 16.7 G | 8.66 G | 11.9 MiB |

- With gzip, unwrap takes 4× less wall time than either tool, and 35–44% fewer instructions in total, since all its
  CPU time is decoding and hashing.
- With xz, it is 5× faster in wall time for 6% more instructions: one xz decoder per writer, a window each.
- Its xz peak (151 MiB) is those writers' windows. bsdtar decodes one member at a time.

The review's checks are in `XARForgeryTests`:
- `failuresAreBounded`: a 26 KB TOC no longer lists 180 MB of failures.
- `hardLinks`: duplicate ids, links to a symbolic link, links out of order in folders.
- `tableOfContents`: a TOC size past deflate's ratio.

`.pkg`/`.mpkg` stay unsupported by the user's decision (opening one as plain XAR would be one line); ACLs and
`FinderCreateTime` aren't restored.

## 2026-12-11 malloc round total (`sweep-after` → `round-after`, quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The two sections below plus Disk's allocation-free lane jobs, BytesCompression's stream sources and one-reader slices,
the tar walker on Disk's `ExtendedAttributeBlob.append(name:value:)` (its own copy of the encoding removed: SDK-tar-gz
1,084 → 1,077), and Bytes' `RawStorage`.

| Row | sweep-after mallocs | round-after mallocs |
|---|---:|---:|
| Open and verify: synthetic | 30 | 9 |
| Extract: synthetic: none / archived / lzfse | 12,000 / 15,000 / 16,000 | 910 / 1,088 / 1,129 |
| Extract: coverage tree | 1,712 | 1,022 |
| SDK-tar-gz | 3,587 | 1,077 |
| SDK-cpgz | 2,945 | 1,072 |
| SDK-aar | 2,635 | 1,224 |
| StreamArchive-tar-1000files / 4000files | 1,009 / 1,594 | 547 / 558 |
| StreamArchive-cpio-1000files / 4000files | 1,034 / 1,606 | 537 / 547 |
| CompressedFile-gz-8MiB / 32MiB | 283 / 404 | 230 / 231 |
| CompressedFile-bz2-8MiB / 32MiB | 549 / 716 | 449 / 476 |

Thresholds re-taken from `round-after` (15 gates, e.g. SDK-tar-gz 3,598 → 1,078, StreamArchive-tar-4000files 1,598 →
559, CompressedFile-gz-32MiB 406 → 232). Times: two quiet reruns of CompressedFile-gz-32MiB read 11 ms against 11
(`round-after`'s 15 was an outlier). List is unchanged (~31,000: a String per entry; the borrowed entry view wasn't
done).

## 2026-12-11 malloc round, follow-up: one segment table (baselines `f-before` → `f-after`, M3 Ultra, Swift 6.4.4, under load)

`AEAArchive`'s three per-segment tables (checksums, stored MACs, keys) are one `[SegmentSecrets]` (key, MAC, and
checksum inline, 32 bytes at most), reserved once; `identifier` is an `InlineArray<32, UInt8>` (the hash as returned);
the signature field is parsed where it's stored on the signed profile and decrypted into an `InlineArray<128, UInt8>`
on the encrypted ones. `segments` stays a public `[AEASegment]`.

| Row | Mallocs before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| Open and verify: synthetic | 13 | 9 | 1.377 M | 1.335 M (−3.1%) |

The benchmark's `SegmentDecoder` as a `~Copyable` struct (it crashed in release in `_swift_release_dealloc`) didn't
reproduce standalone: the same struct over `Decompressor?` and `RawStorage?`, made and dropped through a `consuming`
function, kept in a class's optional between async closures (`take()!`, decode, `= consume`), runs clean in release
(`~/Scratch/malloc-round.noindex/noncopyable-crash`). Not reduced further.

## 2026-12-11 malloc round: walker buffers, the prologue in one buffer (baselines `b-before` → `b-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

Judged by mallocs and instructions only (two other agents were building and testing); times need a quiet machine.

- **Tar**: pax `SCHILY.xattr.` attributes are written straight into a reused blob in Disk's `XAT` form (no String
  per name, no `Array(value)`, no `ExtendedAttributeBlob` growing three times per attribute); the pending and emitted
  entries' blobs are swapped, not copied (the old `pending.attributes.bytes` + AppleDouble's was a COW copy per entry).
- **cpio**: the AppleDouble target and its bytes are reused from entry to entry (were new per `._` entry).
- **Open and verify**: `AEAPrologue` keeps the prologue's bytes once and its fields are `RawSpan` ranges of them (were
  seven copies; public API: `bytes` added, the fields' type changed, no client used them); the fixed head and the
  decrypted root header are on the stack; the signature is checked against a SHA-256 digest taken in three pieces
  (before the field, zeros, after) instead of a zeroed copy; the main key's info is sized once. The benchmark loads
  and PEM-decodes its key in setup (about 8 of the 17).
- **StreamArchive**: the uncompressed tar's decoders were already one (BytesCompression's `FileBlocks` without
  `decoders:`, landed before `b-before`): the rows are unchanged here.
- `JSON.swift`'s exact reserve per run (quadratic in a string of escaped quotes) grows by doubling; the three
  `maxDuration: .seconds(10)` configs are 5 s.
- Not done: the benchmark's `SegmentDecoder` as a `~Copyable` struct crashed in release builds (`_swift_release_dealloc`,
  both decoder kinds; the class doesn't): kept as a class, not yet reduced.

| Row (p50) | Mallocs before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| SDK-tar-gz | 1,971 | 1,079 | 7.797 G | 7.697 G (−1.3%) |
| SDK-cpgz | 1,446 | 1,075 | 7.621 G | 7.508 G (−1.5%) |
| SDK-aar | 1,228 | 1,224 | 7.860 G | 8.003 G (+1.8%, file-system row) |
| Open and verify: synthetic | 30 | 13 | 1.585 M | 1.377 M (−13.1%) |
| StreamArchive-tar-1000files | 546 | 546 | 997 M | 996 M |
| Extract: synthetic: archived | 1,093 | 1,095 | 410 G | 410 G |
| List: synthetic | 31,000 | 31,000 | 270 G | 270 G |

Every other row is unchanged within its spread (`Tools/bench-table NativeAEA b-before b-after`).

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (Bytes' and Disk's shared primitives, BytesCompression's decoder
shape, the archive packages' adoption): the full suite in a worktree at 26c0059 and in a frozen copy of the working
tree, one after the other. Judged by instructions and mallocs only (Spotlight and another agent's tests were running).
No row regressed: by each row's minimum, no instruction count rose more than 0.5% (`SDK-cpgz`'s p50 +1.2% is a
file-system row's spread), and mallocs are within each row's run-to-run spread (`SDK-aar` 2,650 → 2,630 at the minimum).

| Row (p50s, `Tools/bench-table`) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| CompressedFile-bz2-32MiB | 3.213 G | 3.211 G | -0.1% | 720 | 716 |
| CompressedFile-bz2-8MiB | 807 M | 806 M | -0.1% | 551 | 549 |
| CompressedFile-gz-32MiB | 127 M | 127 M | 0% | 406 | 404 |
| CompressedFile-gz-8MiB | 33 M | 33 M | 0% | 286 | 283 |
| CompressedFile-xz-32MiB | 748 M | 747 M | -0.1% | 413 | 411 |
| CompressedFile-xz-8MiB | 205 M | 205 M | 0% | 292 | 291 |
| CompressedFile-zst-32MiB | 233 M | 233 M | 0% | 409 | 407 |
| CompressedFile-zst-8MiB | 59 M | 59 M | 0% | 288 | 287 |
| Decode segment 0: synthetic: bytes | 1.19 G | 1.19 G | 0% | 0 | 0 |
| Decode segment 0: synthetic: system | 929 M | 929 M | 0% | 0 | 0 |
| Extract: coverage tree | 2.248 G | 2.246 G | -0.1% | 1,706 | 1,712 |
| Extract: synthetic: archived | 410 G | 411 G | +0.2% | 15 K | 15 K |
| Extract: synthetic: archived: progress | 410 G | 411 G | +0.2% | 15 K | 15 K |
| Extract: synthetic: lzfse | 538 G | 540 G | +0.4% | 15 K | 16 K |
| Extract: synthetic: none | 301 G | 301 G | 0% | 12 K | 12 K |
| List (decode, verify, parse): synthetic: bytes | 270 G | 270 G | 0% | 31 K | 31 K |
| Make segment decoder: synthetic: bytes | 8,027 | 7,963 | -0.8% | 1 | 1 |
| Make segment decoder: synthetic: system | 7,483 | 7,323 | -2.1% | 3 | 3 |
| Open and verify: synthetic | 1.572 M | 1.572 M | 0% | 30 | 30 |
| Parse headers: cpio newc 4,000 | 2.501 M | 2.501 M | 0% | 0 | 0 |
| Parse headers: cpio odc 4,000 | 1.053 M | 1.053 M | 0% | 0 | 0 |
| Parse headers: synthetic segment 0 | 75 K | 75 K | 0% | 0 | 0 |
| SDK-aar | 8.447 G | 8.439 G | -0.1% | 2,653 | 2,635 |
| SDK-cpgz | 7.969 G | 8.061 G | +1.2% | 2,941 | 2,945 |
| SDK-tar-gz | 8.141 G | 8.145 G | 0% | 3,593 | 3,587 |
| StreamArchive-cpio-1000files | 973 M | 976 M | +0.3% | 1,034 | 1,034 |
| StreamArchive-cpio-4000files | 3.907 G | 3.905 G | -0.1% | 1,610 | 1,606 |
| StreamArchive-tar-1000files | 972 M | 969 M | -0.3% | 1,016 | 1,009 |
| StreamArchive-tar-4000files | 3.863 G | 3.848 G | -0.4% | 1,594 | 1,594 |

**Thresholds re-taken for this machine** (`thresholds update sweep-after`, `mallocCountTotal` kept), all of them stale
before this change set (above, 2026-12-10). The counts follow the workers that start, which follow the cores: the
`CompressedFile-*` rows aren't flat in the size here (gz 286 at 8 MiB, 406 at 32 MiB: 8 pieces start fewer of the 32
decode threads than 32 do; flat on the M1 Max's 10), and the extraction rows carry Disk's 24 writers. So these values
are for an **M3 Ultra (24 performance cores, 32 in all)**; another Mac needs its own `thresholds update`. Old → new:
CompressedFile bz2 287 → 551/720 (8/32 MiB), gz 139 → 286/406, xz 145 → 294/412, zst 142 → 287/409; SDK-aar 656 →
2,647, SDK-cpgz 17,918 → 2,956, SDK-tar-gz 40,444 → 3,598 (both left from before the post-pass fixes, far above);
StreamArchive cpio 274 → 1,038 (1,000 files) and 284 → 1,609 (4,000), tar 279 → 1,014 and 293 → 1,598. Tolerances
unchanged (±4, ±6, SDK ±1%). `thresholds check` passes. (The StreamArchive and Native7z rows grow by about 570 from
1,000 to 4,000 files in both trees: not from this change set, and not attributed here.)

## 2026-12-10: expected work through Disk (baselines `phasec3-aea-before` → `phasec3-aea-after`, under load)

`NativeArchives/ARCHITECTURE.md`'s shared shape, phase C3: the walker's planned totals are Disk's `ExpectedWork`;
`limitExceeded` reads "needs more memory to decompress than allowed"; tests take `.diskLifetimes` from `DiskTesting`.
M3 Ultra, macOS 27.2.1, load average 18–37: instructions and mallocs only.

| Row | Instructions before | after | Mallocs before | after |
|---|---:|---:|---:|---:|
| SDK-aar | 8,850 M | 8,959 M | 2,643 | 2,651 |
| StreamArchive-cpio-1000files | 999 M | 1,010 M | 961 | 966 |
| StreamArchive-cpio-4000files | 4,033 M | 4,033 M | 1,542 | 1,533 |
| StreamArchive-tar-1000files | 999 M | 1,005 M | 960 | 1,013 |
| StreamArchive-tar-4000files | 3,982 M | 3,991 M | 1,593 | 1,592 |

No change beyond the noise of multi-threaded rows. `Thresholds/` is stale for these rows before and after this change
(`SDK-aar` 656 against ~2,650 measured, `StreamArchive-*` ~280 against 960–1,600, `SDK-cpgz`/`SDK-tar-gz` far above
what they measure now): not updated here.

## 2026-12-05 (later still): choosing how extracted files are stored

`--disk-compression` (and `ArchiveOptions.diskCompression`, the app's Settings picker) now takes a codec as well as
`archived` and `none`: every file APFS-compressed with it where that saves space (`aa extract`'s rules), whatever the
archive asks. Every codec `decmpfs` reads is in BytesCompression, in Swift: LZBITMAP, LZFSE, LZVN, and zlib, now also
in its resource-fork form (type 4, Disk/RESULTS.md: the first probe's layout lacked the resource map), at levels 1–9.

**First, quickly** (10 s): BytesCompression's encoders on a 1/16 sample of Xcode's files (8,000 files, 692 MB), every
64 KiB chunk alone, `aa extract`'s rules, 4 KiB blocks allocated, CPU summed over 24 threads
(`~/Scratch/apfs-codecs.noindex/eval`):

| Setting | Saved | Encode CPU | Encode per core | Decode per core |
|---|---:|---:|---:|---:|
| LZBITMAP | 67.0% | 1.64 s | 423 MB/s | 4,535 MB/s |
| zlib 1 | 68.7% | 2.21 s | 314 MB/s | 1,106 MB/s |
| LZFSE | 70.2% | 3.07 s | 225 MB/s | 1,718 MB/s |
| zlib 3 | 70.1% | 3.71 s | 186 MB/s | 1,050 MB/s |
| zlib 5 | 70.9% | 4.31 s | 160 MB/s | 1,084 MB/s |
| zlib 6 | 71.1% | 4.94 s | 140 MB/s | 1,089 MB/s |
| zlib 9 | 71.3% | 11.45 s | 60 MB/s | 1,096 MB/s |
| LZVN | 63.6% | 4.79 s | 144 MB/s | 1,820 MB/s |

LZVN is beaten on both counts (by LZFSE); zlib 2–4 by LZFSE; 7–9 save 0.1–0.2 points more than 6 for 1.2–2.3x its CPU.

**Then Xcode, whole** (interleaved, 2 rounds each, means; space by `du`, then every file read back once through
`decmpfs`, 24 readers; `e2e.sh`):

| Xcode 27.3 beta 2 `.aea` | Extract | CPU | Space | Read back |
|---|---:|---:|---:|---:|
| `none` | 5.03 s | 53.9 + 18.2 s | 10.73 GB | 2.5 s |
| `lzbitmap` (what `archived` writes for this archive) | 7.39 s | 79.8 + 26.8 s | 4.22 GB | 3.2 s |
| `zlib1` | 7.33 s | 88.9 + 26.5 s | 4.10 GB | 5.1 s |
| `lzfse` | 7.60 s | 101.4 + 26.2 s | 3.94 GB | 3.7 s |
| `zlib` (6) | 8.50 s | 131.6 + 26.0 s | 3.86 GB | 5.2 s |
| `zlib9` | 11.54 s | 220.3 + 25.7 s | 3.86 GB | 5.1 s |
| `lzvn` | 8.50 s | 124.3 + 28.6 s | 4.25 GB | 3.8 s |

| Xcode 27.2 RC `.xip` | Extract | CPU | Space | Read back |
|---|---:|---:|---:|---:|
| `archived` (`xip --expand`'s LZVN forks over 16 KiB) | 9.57 s | 109.3 + 29.1 s | 4.04 GB | 3.4 s |
| `none` | 7.36 s | 44.9 + 27.2 s | 9.75 GB | 3.0 s |
| `lzbitmap` | 9.30 s | 69.5 + 34.0 s | 3.90 GB | 3.5 s |
| `lzfse` | 9.81 s | 89.5 + 34.2 s | 3.64 GB | 3.8 s |
| `zlib` (6) | 10.68 s | 117.8 + 34.0 s | 3.59 GB | 4.8 s |

**The choices** (`DiskCompressionMode.choices`, fastest to smallest): `none`, `lzbitmap`, `lzfse`, `zlib`. On 24 cores
the extraction is bound by the file system, so LZFSE's extra CPU costs 0.2–0.5 s for 0.26–0.28 GB; zlib 6 saves
another 0.05–0.08 GB for 0.9 s and reads back 40% slower than LZFSE. Left out: zlib 9 (3 s more for nothing), zlib 1
(LZBITMAP's time, LZFSE's read-back is faster and its files smaller), LZVN (dominated); all still accepted by name. On
fewer cores the CPU column decides more of the time (zlib 6 takes 1.65x LZBITMAP's). The `.xip` also extracts faster
and smaller with `lzbitmap` than as the archive asks (9.30 against 9.57 s, 3.90 against 4.04 GB).

The setting covers Apple's archives (`.aea`, `.aar`, `.xip`); ZIP, 7z, and the Mac encodings write plain files.

## 2026-12-05 (later): faster than xaea everywhere; lanes, the tail, MAC-only verification

An adversarial review of the decode and write sides for idle cores, then fixes (Disk/RESULTS.md has the write side's).
Idle machine, interleaved, order rotated, medians of 5 rounds (extraction rows: the final 3-round run with the file
system width at 5), CPU as user + system, peak footprint; `~/Scratch/xaea.noindex/bench.sh`. "Before" is the build at
the start of the pass (the section below).

| Xcode 27.3 beta 2 `.aea` | xaea | Before | Now | Now against xaea |
|---|---|---|---|---|
| Extract, APFS-compressed | 9.87 s, 81.9 + 39.9 s, 4.02 GB | 7.97 s, 80.5 + 33.8 s | **7.50 s**, 79.5 + 26.8 s, 1.44 GB | 24% faster |
| Extract, plain | 5.21 s, 57.2 + 21.6 s, 4.45 GB | 5.30 s, 54.3 + 20.9 s | **5.03 s**, 54.0 + 18.1 s, 1.55 GB | 3% faster |
| Extract, quarantined (the archive carries `com.apple.quarantine`) | doesn't write it | 9.22 s, 80.5 + 40.8 s | **8.50 s**, 79.4 + 31.9 s | |
| Verify, MACs and checksums (`inspect --verify`, `-t`) | 2.71 s, 0.78 GB | 2.04 s, 1.94 GB | **1.87 s**, 56.8 s, 2.99 GB | 31% faster |
| … nothing written (`extract --dry-run`) | 2.10 s, 2.38 GB | | 1.87 s | 11% faster |
| MACs only (`inspect --verify --no-checksums`, `--authenticate`) | 0.17 s, 4 MB | (no such mode) | **0.05 s**, 0.8 s CPU, 68 MB | 3.4x |
| List (`-l`) | | 2.04 s | **1.88 s** | |
| Decrypt to a file (`-o`) | | 2.22 s | **2.00 s** | |
| `.xip` verify (Xcode 27.2 RC) | can't read it | 1.63 s | **1.59 s** | |

xaea's `cat` (one member to stdout) has no counterpart here. Every extraction's manifest (every attribute, data
hashes) is byte-identical to the build before the pass: the quarantined `.aea` (167,542 lines) and the `.xip`.

**What changed, decode side**

- **The tail is claimed largest-stored-first.** The last `decoders + extraBuffers` segments (nothing after them can use
  a freed decoder) decode in order of stored size, longest first, so the run doesn't end on one long segment with 31
  cores idle. Verify 2.04 → 1.87 s with the next two.
- **Readers get a deeper window and a budget by memory**: `4 × decodeThreads` extra buffers when nothing holds buffers
  (verify, list, decrypt), within `min(memory / 8, 100 MiB a core)` (3.1 GiB here; `AEAReadOptions.bufferBudget` is
  `Int?`, `nil` choosing). Peak 1.94 → 2.99 GB for those modes; extraction keeps 8 extra buffers and 1.4–1.5 GB.
- **Decrypting decoders write their own segments** (`pwrite` at the segment's offset once its MAC and checksum pass),
  in any order; the consumer only tracks how far the file is whole, and a failure truncates to that through the open
  file. In order by one task, the last writes came after all the decoding. 2.22 → 2.00 s.
- **`--authenticate`** (`AEAArchive.authenticate`): every segment's MAC, no decryption or decoding, a task per core over
  the mapping, two adjacent segments' HMACs hashed together a megabyte at a time (BytesCrypto's two-stream SHA-256:
  `sha256h` is latency-bound, two interleaved streams run 1.52x one). 62–65 ms one stream at a time, 46–50 ms paired;
  pairing only when segments outnumber tasks (4 segments on 4 tasks were slower paired).
- pbz block headers read up front (at most 4,096 blocks), listings buffered (`Console.Lines`).

**Rejected or not done**: pairing SHA-256 in verify and extract (the MAC there runs beside a decoder that owns the
core: needs the decoder restructured); a register tie in the two-stream kernel (needs inline assembly; ~0.1 s of CPU);
a `cat` mode.

## 2026-12-05: against xaea; a decode window chosen by its reader

[xaea](https://github.com/timsutton/xaea) v0.2.2 (Rust; the notarized release binary, universal): Xcode's `.aea`
with lzma-turbo (a port of 7-Zip's LZMA decoder with its hand-written aarch64 loop), segment MACs and checksums on its
decoder threads, every file-system call on writer threads (6 plain, 10 compressing), and up to 160 decoded segments
ahead (1/8 of memory). It writes contents, modes, and APFS compression (LZBITMAP, `aa`'s inline and fork layout); no
times, extended attributes, flags, or quarantine. `nunarchive --no-quarantine` writes those too (all of `aa extract`'s
metadata), so it does at least xaea's work. Interleaved, order rotated each round, the output deleted and `sync`ed
between runs, the machine otherwise idle (the runs themselves load it 5–14); `/usr/bin/time -l`, medians of 5 rounds,
CPU and peak footprint means. Driver: `~/Scratch/xaea.noindex/bench.sh`.

| Xcode 27.3 beta 2 `.aea` | xaea | nunarchive | |
|---|---|---|---|
| Extract, APFS-compressed (xaea's default) | 9.78 s, 81.9 + 40.4 s CPU, 4.01 GB | **8.01 s**, 80.4 + 34.1 s, **1.40 GB** | 18% faster |
| Extract, plain (`--no-compress`, `--disk-compression none`) | 5.55 s, 57.3 + 21.6 s, 4.31 GB | **5.31 s**, 54.1 + 21.1 s, **1.50 GB** | 4% faster |
| Decode and verify, nothing written (`--dry-run`, `-t`) | 2.08 s, 58.0 + 0.9 s, 2.44 GB | 2.58 s, 54.4 + 0.6 s, 1.06 GB | 24% slower |
| … with the window below | | **2.04 s**, 56.4 s, 1.93 GB | 2% faster |

**Why verifying was slower with less CPU**: 21 of 32 cores busy (54 s in 2.58 s) against xaea's 28. Segments decode in
parallel but are consumed in order, and LZMA's time per byte varies about 4x with content: a slow segment keeps every
buffer decoded after it, and 8 extra buffers beyond 32 decoders let the rest run only 8 ahead. `--extra-buffers 40`:
2.18 s; 64: 2.05 s (1.9 GB). The `.xip` (Xcode 27.2 RC) the same: 2.03 → 1.65 s at 64.

**The change**: `AEAReadOptions.extraBuffers` is optional; `nil` (the default, and nunarchive's when the option is
left out) chooses by the reader (`resolvedExtraBuffers(held:)`): 8 when writers hold buffers (extracting), twice the
decoders when nothing does (verifying, listing, decrypting to a file). The budget still caps it (64 MiB a core). Old
against new, 4 interleaved rounds:

| Run | Old | New | Peak |
|---|---:|---:|---|
| `.aea` verify (`-t`) | 2.60 s | **2.04 s** (−22%) | 1.06 → 1.93 GB |
| `.xip` verify | 2.03 s | **1.64 s** (−20%) | 0.82 → 1.67 GB |
| `.aea` extract, compressed | 8.10 s | 7.98 s | 1.41 → 1.42 GB |
| `.aea` extract, plain | 5.39 s | 5.36 s | 1.49 → 1.50 GB |

**Tried for extraction and rejected** (3 rounds each, wall times):

| Variant | Compressed | Plain |
|---|---|---|
| Default (6 writers in the kernel, 24 writers, 32 decoders, 8 extra) | 7.85–8.26 s | 5.40–5.75 s |
| 40 or 64 extra buffers (1.9 GB) | 7.85–8.30 s | 5.26–5.52 s (64) |
| 16 decoders (xaea's half the cores when compressing) | 8.10–8.28 s, 1.09 GB | |
| File-system width 4 / 8 / 10 | 8.29–8.83 / 8.08–8.36 / 8.51–8.75 s (system time 27 / 41 / 46 s, against 34) | 5.46–5.80 s (8) |
| 32 writers | 7.96–8.06 s | |
| The two plain `.pkg`s (483 MB) stored plain from the start | 7.86–8.24 s against 7.74–8.33 s; 1.4 s less CPU | |

The last is the cost of finding that a fork doesn't pay: `CoreTypes.pkg` (313 MB) and `XcodeSystemResources.pkg`
(170 MB), 83–85% of the way through the stream, are compressed, then read back (17,664 `fgetxattr`s) and written
plain. A throwaway build skipping files starting `xar!` over 100 MB gave the same tree and no wall time back. xaea gives
up on a file after 2 MiB saving under 2%, which can't keep `aa`'s bytes (later chunks can make a fork pay).

**System calls** (`Tools/syscalls`, one compressed extraction each):

| | nunarchive | xaea |
|---|---:|---:|
| `fsetxattr` | 168,901 | 161,826 |
| `openat` / `open` | 137,469 | 138,668 (12,452 failed) |
| `close` | 137,482 | 126,224 |
| `fchflags` / `fsetattrlist` | 112,922 / 12,968 | 124,913 / 0 |
| `fstat` / `fchmod` | 0 / 0 | 124,918 / 14,993 |
| `mkdirat` / `mkdir` | 30,083 | 90,486 (60,404 failed) |
| `symlinkat` / `symlink` | 11,254 | 11,254 |
| Thread pool: `workq_kernreturn`, `bsdthread_ctl` | 230,154, 170,554 | (semaphores: 20,240 waits) |

The extra `fsetxattr`s are the archive's own attributes, which xaea drops. The pool's calls are writers' waits for a
file-system permit resumed: 94,360 wakes from `swift_task_enqueueGlobalImpl`, 130,066 QoS changes from Swift's
`flagAsRunning`; 9.7 s of CPU on 32 cores, off the critical path (more writers or a wider limit didn't help).

## 2026-11-28, step 8: record macros, cpio headers by word (baselines `macro-before` → `macro-p2b` … `macro-p6`, M1 Max)

New rows: "Parse headers: cpio odc 4,000" and "… newc 4,000" (headers alone,
parsed from memory: the extraction rows are file-system work).

| Row | Before | After | |
|---|---:|---:|---|
| Parse headers: cpio newc 4,000 | 8.806 M instr, 965 µs | 2.501 M, 135 µs | the hex reader (`read(_:asciiHexDigits:)`), forced inline |
| Parse headers: cpio odc 4,000 | 1.045 M, 49 µs | 1.045 M, 49 µs | `OdcHeader` (`@Magic`, `@Field(octal:)`) |
| Parse headers: synthetic segment 0 | 75 K | 75 K | `EntryPrefix` (`@Magic(oneOf: "AA01", "YAA1")`) |
| Open and verify: synthetic | 1.848 M | 1.848 M | `@Magic` in `PrologueHead`, `XARHeaderRecord` |

newc's parser keeps the reader's initializer and span getters as calls (13 forced-inline reads outgrow the inliner);
taking its 104 bytes as generated records do measured 2.578 M (+3.1%) with the same calls (`macro-review`), so it
stayed. `HeaderErrorTests` pins every root header, prologue, XAR header, and entry prefix error.

## 2026-11-27/28, step 7: an archive's own duplicate names (baselines `step7-before` → `step7-after`, M1 Max, under load)

Disk decides what two entries that are one item do
(`ExtractionSettings.duplicates`, folded and confirmed by the volume); NativeAEA's walkers pass every entry on whole,
and its options carry the policy (`AEAExtractionOptions.disk`). No code here changed for the policy itself;
`AEAStatistics` gained `duplicatesDropped`, `topLevelNames` (Disk's report: Archive Utility's one-item-or-a-folder
count), and `failures` (entries failed without stopping: `.fail`'s duplicates with `stopsOnFirstFailure` off).

**The default, `.keepLast`, is the command-line tools'** (probes in `~/Scratch/step7-aea.noindex/probes` and the plan's
measurements): `aa extract` (aar, and cpio, which `xip --expand` reads with the same library; `xip --expand` itself
refuses any `.xip` Apple didn't sign), bsdtar, and `ditto -x` keep the later entry; bsdcpio keeps the first without
`-u`, as it keeps any existing file; Archive Utility keeps the first (`.keepFirst`, NativeArchives' expansion). Where
they differ from Disk, checked by `DuplicateTests.matchesTheReferenceTools` and `CoverageBulkTests`:

| Case | Reference tool | Ours (`.keepLast`) |
|---|---|---|
| `Readme.txt` then `README.txt` | `aa`, `ditto`: the first's name, the later's contents; bsdtar: the later's name | the later's name (bsdtar's) |
| A file `data`, then a directory `DATA/` and `DATA/x.txt` | bsdtar unlinks the file and makes the directory; `aa`, `ditto` fail the directory | a directory never replaces a file: both fail without stopping (thrown at the end) |
| A link `Link`, then a file `link` (collisions.aar) | `aa` makes links last: its link outlives the file | in archive order: the file |
| A replaced file with attributes and `uchg` | `aa`: the later's contents and flags, **the first's attributes** (`user.second` lost) | the later's contents, flags, and attributes only |
| A link `evil` (outside), then `evil/planted` | `aa`: `evil` a directory holding `planted`, the link failed (exit 1); bsdtar, bsdcpio: the link, `planted` refused | `.keepLast`: `aa`'s tree, no failure; `.keepFirst`: the link, `planted` dropped; `.fail`: the link, `planted` refused. Nothing written outside under any |

**Cost** (process-wide instructions and mallocs; other agents were building, so times aren't compared):

| Row | Instructions | Mallocs |
|---|---:|---:|
| StreamArchive-cpio-1000files | 1.051 → 1.052 G (+0.1%) | 302 → 338 |
| StreamArchive-cpio-4000files | 4.251 → 4.211 G (−0.9%) | 308 → 350 |
| StreamArchive-tar-1000files | 1.070 → 1.061 G (−0.8%) | 308 → 345 |
| StreamArchive-tar-4000files | 4.312 → 4.289 G (−0.5%) | 316 → 358 |
| CompressedFile-{gz,zst,xz,bz2} (8 and 32 MiB) | 32 M–3.2 G, unchanged | 130/131/137/278 → 139/142/145/287 |

The planner's claims cost nothing these rows resolve (−0.9% to +0.1%: under the plan's 1% budget, on the serial
walkers, where the planner runs on the walking task). Mallocs rise by a fixed 8–11 per extraction (one entry) and
36–42 for 1,000–4,000 entries, and by 11–14 rather than 6–9 from 1,000 to 4,000 entries: Disk's claims table and arena
doubling, its job states' chunk directory (Disk/RESULTS.md), never per entry. Thresholds re-taken with these numbers
(their tolerances unchanged: ±4, ±6).

**The SDK-shaped set** (`Tools/test-data fetch sdk-shaped`: 6,649 items, 91 MB of a macOS SDK), new rows (3
iterations; times provisional):

| Row | Instructions | Mallocs | Wall |
|---|---:|---:|---:|
| SDK-aar (`aa archive`, LZFSE) | 12.0 G | 36,712 | 0.72 s |
| SDK-tar-gz (`/usr/bin/tar -czf`) | 11.0 G | 76,208 | 0.63 s |
| SDK-cpgz (`ditto -c -z`) | 7.9 G | 27,533 | 0.43 s |

Mallocs per item here (4–11) are the items' extended attributes: every item carries `com.apple.quarantine` (and
`com.apple.provenance`, left out) in the archive. `--allocation-stacks`: in SDK-tar-gz, about 5 per item in
`TarWalker.apply(key:value:)` (the pax `SCHILY.xattr.com.apple.quarantine`: its name, value, and record) and about 1 at
`TarWalker.swift:443`; in both rows, about 4 per deferred file in Disk's `deferredPass` (PostPasses.swift:293–294:
two `deferred.filter`s, unspecialized, a copy of each element boxed) and 9.6 K for 565 directories in
`directoryPass`'s `filter` and `sorted(by:)` (line 408, boxed copies per comparison): 26 K and 10 K of SDK-aar's 37 K.
Step 7 split the deferred pass's one `filter` into two and added the directory pass's: proposed to Disk (index loops,
or filtering indices). Thresholds: ±1% (one more malloc an item is 9–24%).

**Tests** (`DuplicateTests`; bulk `DuplicateBulkTests`, `SDKShapedBulkTests`, `CoverageBulkTests.collidingNamesByPolicy`):
the five cases (one path twice, a case pair, NFC then NFD, a directory twice with two modes, a file and a directory in
both orders) in aar, tar, and cpio under each policy, names exact, the counts, the progress at its totals and
`topLevelNames`; with failures expected, again with `stopsOnFirstFailure` (the same tree, then a throw); against `aa`,
bsdtar, `ditto`, bsdcpio on the same archives; on case-sensitive APFS, HFS+, and exFAT images (bulk). aar and cpio
hard-link clusters whose first name drops (written hidden, linked from there) or is replaced; tar links to dropped and
replaced names (the tree bsdtar makes, link groups included); `._NAME` after a dropped or replaced entry (ditto's
layout); a replaced entry with attributes and `uchg` (made by `aa archive`); one writer; `collisions.aar` against
`aa`'s manifest under each policy; the SDK-shaped `.aar`, `.tar.gz`, `.cpgz` against their reference manifests (the
listed differences: plain files where `aa` and bsdtar compress again, `ditto`'s extraction times on links). Broken once
each, and seen failing: the statistics not copied from Disk's report (134 issues), the policy not passed to Disk
(105), the cluster's first name not planned `hardLinked` (30), a cluster's later names left out of the progress's
total (6).

## 2026-11-27, later: tar, cpio, parallel decoding, the review (M1 Max, idle)

Step 6's rest (`NativeArchives/RESULTS.md` has every table and what the review left). `StreamArchive` walks tar and cpio
(`TarWalker`, `CpioWalker`), plain or compressed; `CompressedFile` and `StreamArchive` decode through
BytesCompressionAsync's `ParallelStreamSource` (xz blocks, Zstandard frames, bzip2 blocks at once). Through
`nunarchive -d`, against each format's tools (`hyperfine`, warm cache, output on the same SSD):

| | nunarchive | Fastest other |
|---|---:|---|
| `.xz` (multi-block) / `.bz2` / `.zst` (pzstd's) / `.gz`, 1 GB | **277 ms / 1.95 s / 189 ms / 762 ms** | `xz` 963 / `pbzip2` 29.4 s / `pzstd` 242 / `libdeflate-gunzip` 871 |
| A `.tar` / `.tar.xz` / `.tar.bz2` | **0.99 / 1.05 / 1.22 s** | `gtar` 3.2 / 3.2 / 6.0 |
| C `.tar` / `.tar.gz` / `.tar.zst` | **174 / 764 / 768 ms** | `bsdtar` 249 / 1,085 / 913 |
| A / B / C `.cpgz` | **1.02 s / 252 ms / 764 ms** | `ditto -x` 11.6 s / 320 / 985 |

- **The single files' xz and bz2 rows went parallel** (the findings of the section below): `.xz` 1,333 → 277 ms
  (`xz -T0` 963), `.bz2` 14.9 → 1.95 s.
- **Disk now writes one file's pieces in order** (Disk/RESULTS.md, same date): APFS serializes one file's writes, and
  writers racing for them cost 40%; it was the last loss (pzstd's file, 275 ± 40 against 242 ms before).
- **Mallocs**: `StreamArchive-{tar,cpio}-{1000,4000}files` flat (no malloc per entry; the review's fixes added none);
  `CompressedFile-bz2` 278/279 and `-xz` 137/138 at 8/32 MiB (re-taken: the parallel source's decoders, made once),
  gz and zst unchanged.
- **The review** (13 findings in the walkers and Disk, all with tests in `TarEdgeTests`): LESSONS.md, "tar and cpio".

## 2026-11-27: single compressed files (`CompressedFile`; baseline `single-files`, M1 Max)

Step 6 of the archive layer (`NativeArchives/RESULTS.md`): `.gz`, `.bz2`, `.xz`, `.zst`, and `.lzma` decoded in order by
BytesCompressionAsync's `StreamBlockSource` (one task, a `ChunkedDecompressor`, copied into 1 MiB pool buffers) and
written by Disk's writers as one file in pieces (`Planner.beginStreamedFile`: the size is known only when the stream
ends, so each piece is queued when the next arrives). Through `nunarchive -d`, against each format's tools, `hyperfine`
(warm cache, output on the same SSD; fixtures in `~/Scratch/archives-measure.noindex/single`, every one decoded byte
for byte first):

| 1 GB, half text, half random (corpus C) | nunarchive | system tools | Homebrew's |
|---|---:|---|---|
| `.gz` (gzip -6) | **797 ms** | `gzip -dc` 1,185 ms | `libdeflate-gunzip` 1,099, `pigz -dc` 1,379 |
| `.zst` (zstd -3) | **782 ms** | — | `zstd -dc` 834 |
| `.xz` (xz -T0 -3: 24 blocks) | 1,333 ms | `compression_tool -decode -a lzma` 2,467 | `xz -dc` **706** |
| `.bz2` (bzip2 -9) | **14.9 s** | `bzip2 -dc` 31.2 s | `pbzip2 -dc` 30.0 |

| 100 MB of text (corpus B's) | nunarchive | system tools | Homebrew's |
|---|---:|---|---|
| `.gz` | 141 ms | `gzip -dc` 194 | `libdeflate-gunzip` **137**, `pigz` 192 |
| `.zst` | 139 ms | — | `zstd -dc` **137** |
| `.xz` (5.9 MB) | 220 ms | `compression_tool` 354 | `xz -dc` **93** |
| `.lzma` (0.75 MB) | **63 ms** | — | `xz --format=lzma -dc` 87 |
| `.bz2` | **555 ms** | `bzip2 -dc` 2,002 | `pbzip2 -dc` 1,927 |

- **Every system tool is beaten on every format**, by 1.4–3.6x. Of Homebrew's, `libdeflate-gunzip` and `zstd` are
  even on text (within 3%) and behind on the 1 GB file; `xz` wins on `.xz` (1.9x and 2.4x): xz 5.x decodes a
  multi-block file's blocks in parallel (136 MiB resident), where one stream is one task here. Per core we're ahead:
  the same text as `.lzma` (one block) decodes in 52 ms against xz's 60 (`-t`, no output). Multi-block xz in parallel
  (its index gives every block's place and size) is the finding to work on, with an unspecialized `Int ==` witness on
  the xz path (6% of its samples).
- **bzip2** is twice as fast as `bzip2` on one core already (BytesCompression's decoder); its blocks start at bit
  boundaries with no index, so a parallel decoder has to find them (as `lbzip2` does): the other finding.
- **No allocation per piece or chunk**: mallocs per extraction are 128–131 at 8 and at 32 MiB in every format
  (`CompressedFile-*` rows, thresholds in `Thresholds/`, ±4). The copy from the decoder's chunk into a pool buffer
  stays (measured inside these times: gzip's 1 GB at 1.3 GB/s end to end).

| `CompressedFile-…` (8 → 32 MiB, mixed) | gz | zst | xz | bz2 |
|---|---:|---:|---:|---:|
| Wall time | 3.7 → 14 ms | 4.4 → 17 ms | 21 → 78 ms | 112 → 445 ms |
| Instructions | 33 → 136 M | 56 → 225 M | 204 → 748 M | 782 → 3,120 M |
| Mallocs | 130 → 130 | 130 → 131 | 129 → 129 | 128 → 128 |

## 2026-11-25: buffer leases and the standard library's `Continuation` (baselines `async-before` → `async-after`, M1 Max)

Open items 6 and 26: a `DecodedBlock` is noncopyable and holds its buffer
as a `BlockBufferPool.Buffer` lease, released when the block is dropped. The walkers keep the previous chunk as
`previous: DecodedBlock?` (`previous = consume chunk` releases the one before, as the index's explicit release did);
`decrypt` lets each block's lease end with its iteration; `prepare`'s peek holds a reference of its own; the runner's
wait for the decision is `wait(in:_:)` (one runner, a precondition). The extraction sink still retains the buffers it
keeps by index (lent by the walkers, released by the writers). The synthetic rows:

| Row | Instructions | Mallocs | Time (p50) |
|---|---|---|---|
| Extract: synthetic: none | 301 G → 301 G | 368 → 365 | 4.53 → 4.46 s (−1.5%) |
| Extract: synthetic: archived | 409 G → 409 G | 434 → 435 | 5.99 → 5.91 s (−1.5%) |
| Extract: synthetic: archived: progress | 409 G → 409 G | 434 → 435 | 5.98 → 5.82 s (−2.7%) |
| Extract: synthetic: lzfse | 538 G → 538 G | 442 → 443 | 6.80 → 6.79 s (−0.2%) |
| List (decode, verify, parse): synthetic: bytes | 270 G → 270 G | 31 K → 31 K | 3.61 → 3.65 s (+1.1%) |

Resident peaks equal. Tests: all 89; the cancellation wrapper needed no change. The budget-0 extractions in
`ResourceLimitsTests` take 2.4 s alone and 34 s in the full suite; run beside three other packages' suites they exceeded
their 60 s limit once (they passed on the re-run, and alone).

## 2026-11-24, last: the archive-coverage set, tests by manifest, and the Xcode conformance check (M1 Max)

**The rule now** (AGENTS.md): tests and default benchmark rows run on generated `TestData` sets; Xcode's archives in
`~/Scratch` are only for opt-in timing (`NATIVEAEA_ARCHIVE`, the `Xcode` rows, unchanged) and the conformance check
below. `FormatTests.verifiesXcodesCertificateChain` now skips visibly (`.enabled(if:)` with its reason) instead of
returning early and passing; `XIPTests.verifiesXcodeSignatures` already did.

**The set**, `archive-coverage` (`Tools/test-data fetch archive-coverage`, generator `Disk/Fixtures/archive-coverage`:
`make-tree.py`, `make-archives.sh`, `manifest.py`; about 100 MB, 20 s). One deterministic tree (fixed seeds and times;
two runs give the same manifests item for item, and the same `.aar` bytes): 2,000 small files, large text, random,
and zero files, 24 levels, 255-byte ASCII and UTF-8 names and an 800-byte path, NFC and NFD names, emoji, symbolic
links (relative, absolute, dangling, to a directory, to a link, to the parent), hard links across directories (one
with attributes), extended attributes (empty to 200 KB, Finder info, resource forks, on a directory and on a link),
ACLs with inheritance flags, read-only, private, setuid, setgid, and sticky modes, `UF_HIDDEN` and `UF_NODUMP`, and
APFS-compressed files of each codec (inline, one chunk, many, and one left plain). Archived by `aa archive` (plain,
and LZFSE 1m, LZMA 256k, LZ4 64k, zlib 4m, LZBITMAP 16k, LZRAVEN 1m), `aea encrypt` (profiles 0–5 with LZMA, LZFSE,
LZ4, zlib, LZBITMAP, and none; their test keys beside them), `ditto -c -k --sequesterRsrc --keepParent`, `zip -r -y`;
and a second tree of names that collide only by case, made on a case-sensitive disk image (`hdiutil`, no sudo,
detached on exit). The generator extracts each archive once with `aa extract` or `ditto -x -k`, writes a manifest
(type, mode, flags, time, size, SHA-256, link target, attributes by size and SHA-256, ACL text, hard-link groups;
`com.apple.provenance` and `com.apple.quarantine` left out), and removes the extraction. Every `aa` archive must give
the same manifest, and every `aea` payload must decrypt to `tree-raw.aar` byte for byte, or generation fails. `aa
extract`'s manifest equals the source tree's exactly (`CoverageTests.aaKeepsEverythingTheTreeHolds`).

**Tests.** `CoverageTests.extractsTheCoverageTreeAsAaDoes` (fast: profile 2, LZ4; 0.8 s in debug) and
`CoverageBulkTests` (every codec, every profile, one thread with entries relative to parents, the collisions; the whole
matrix 8 s in debug) compare NativeAEA's tree with aa.json through DiskTestSupport's new `TreeManifest` (paths by
their bytes: Swift's `==` treats NFC and NFD as equal). One difference, kept in the table with its reason:

- `aa archive` of an APFS-compressed file records `UF_COMPRESSED` in `FLG` but no `AFT` (the field naming the codec,
  which Xcode's archives carry). `aa extract` compresses such files again with its default codec; NativeAEA compresses
  only as `AFT` asks, so the 12 compressed files come out plain (contents equal). Worth deciding later: following
  `FLG` with `aa`'s default would match it; the policy today matches every archive Apple ships.
- Case collisions: `aa extract` reports them and carries on (exit 1); NativeAEA stops with `already exists: Name` at
  a file where a directory is, with or without `overwrite`.

Everything else matches `aa extract` exactly: Unicode names byte for byte, every link kind and its time, hard links,
attributes on files, directories, and links, resource forks, ACLs, special modes, flags, nanosecond times.

**Row** `Extract: coverage tree` (the LZFSE `.aar`): what the synthetic archive barely has (links, hard links,
attributes, ACLs, special modes). One run, the machine otherwise idle, 17 samples:

| Row | Instructions | Mallocs | Wall p50 | CPU p50 |
|---|---|---|---|---|
| Extract: coverage tree (2,170 items, 14 MB) | 3,225 M | 6,482 | 185 ms | 371 ms |
| Extract: synthetic: archived (same run, for scale: 30,000 entries, 1 GB, compressed as `AFT` asks) | 412 G | 434 | 6.54 s | 48 s |

About 3 mallocs an item against the synthetic archive's handful for the whole extraction: the attributes, ACLs, and
links take the planner's allocating paths (attachments, the link and directory passes). Not chased here.

**The conformance check** (`XcodeConformanceTests`, `NATIVEAEA_CONFORMANCE=1`): Xcode 27.3 beta 2's `.aea` against `aa
extract` and its `.xip` against `xip --expand`, by manifests, so the two trees never exist at once: the reference's
manifest is made once and cached in `TestData/local-xcode-reference/` (named for the archive and its size: 48 MB for
the `.aea`, 91 MB for the `.xip`), and each extraction first requires `Tools/disk-space --check 20`. Run in release
(`-c release -Xswiftc -enable-testing`): a debug build hadn't finished decoding the `.xip` after 15 minutes. Result
(2026-11-24, M1 Max, release, both tests at once, 188 s with the `.aea` reference made, the `.xip`'s cached):

- **`.aea` against `aa extract`: identical**, all 167,541 items (type, mode, flags with `UF_COMPRESSED`, nanosecond
  times, sizes and SHA-256s, link targets, attributes, ACLs, hard-link groups). `aa` needs the signing key for
  profile 0 (`-sign-pub`; without it, "Main key derivation failed"): the test gives it the leaf's public key from the
  archive's own certificate chain.
- **`.xip` against `xip --expand`: identical but for 1,874 directories' times.** `xip --expand` sets a directory's time
  before it writes what the directory holds, so only directories of directories keep their archived times (the rest
  read `now`), the pass order Archive Utility has (1,877 there, 2026-11-21). NativeAEA leaves every directory at its
  extraction time unless `restoresXIPDirectoryTimes` restores them all; `AEAExtractionOptions`' comment said `xip
  --expand` keeps none, and now says what it does. The test computes the expected set from the reference (each
  directory whose time it kept) and requires exactly it.

## 2026-11-24, latest: `pbz` headers through `PBZ.header`, the carry region ours to size (fix plan D1, D8)

`Writeups/BytesCompression-Review-2026-11-23.md` §3.3 and §3.12, with BytesCompression's API:

- **One `pbz` header reader.** The three places that read a `pbz` stream's header (the first AEA segment in
  `AEAPayload`, an `.aar` in `AppleArchiveFile.init`, a `.xip`'s content) each detected the magic, checked the length,
  and read the block size; now each calls `PBZ.header(_:)` (compression and block size, `nil` when the bytes don't
  start a `pbz` stream, `PBZError.headerCutShort` when they start one but end within its 12 bytes, `.header` for a
  block size of 0 or over 256 MiB). One difference: a `.xip` whose content starts `pbz` with another known letter and a
  bad block size now reports the bad header rather than "isn't a pbzx stream". Test `readsThePBZHeader` (an `.aar` cut
  at every length from 4 to 11 bytes, a block size of 0, 3 bytes of magic, an unknown letter).
- **The carry region is NativeAEA's to size.** `BlockBufferPool` had Apple Archive's 64 KiB header limit built in;
  now each engine is given `carryCapacity` (default none) and NativeAEA passes `AppleArchive.headerCarryCapacity`
  (65,536: an Apple Archive header's 16-bit size, and the cpio walker's header, name, and link target limit) to every
  source a walker reads: AEA segments, a `pbz` stream in them, `.aar` blocks and slices, a `.xip`'s blocks.
  Decryption to a file (`decrypt(to:…)`) reads segments without walking them and passes 0, and the engine's staging for
  a `pbz` stream inside segments has none: 64 KiB less address space per buffer there (never resident: a carry region
  is touched only when a header is carried into it). The test above checks the pools of a `pbz` and a plain `.aar`.

No hot path changed (the headers are read once per archive; the pool reads its carry size from an instance property
instead of a constant, once per `bytes(_:at:count:)`): no benchmark rows were run. Tests: the default set (81 tests).

## 2026-11-24, later: buffers within a budget, metadata refused at the header, XAR's TOC in linear time (fix plan B1–B3, B8's times; baselines `fix-A4-after` → `fix-B-aea-after`, M1 Max, under load)

The review's §1.6 (pools sized by block count × block size), §1.7 (`XAT`/`ACL` blobs gathered whole), §1.8 (XAR's
scanner quadratic in depth), and its minor `T`-time finding. Reproducers in `~/Scratch/compression-review-2026-11-23/files/`;
`seg128.aea`'s key isn't recorded, so the measurements use one made the same way (`aa archive -a raw` of a 2 GiB file of
zeros, `aea encrypt -profile 1 -b 128m -a lzfse`: 1,310,720 bytes, the review's size), with a known key. Release
`nunarchiver`, `/usr/bin/time -l` (maximum resident set), `gtimeout 120`:

| Input | Before | After |
|---|---:|---:|
| `xat-big-blocks.aar` (256 MiB lzma blocks, a 10 GiB `XAT`), listing | 5,110 MB, 1.45 s | 545 MB, 8.3 s |
| the same, extracting | 27.3 GB (32.8 GB footprint), 7.2 s, then Disk's "extended attribute size" | 545 MB, 0.44 s: refused at the header |
| 128 MiB segments (2 GiB of zeros), listing | 2,157 MB, 0.25 s | 949 MB, 0.30 s |
| the same, extracting | 2,158 MB, 1.37 s | 411 MB, 1.57 s |
| `xat-1g.aar` (one 1 GiB `XAT`), extracting | 4,238 MB, then Disk's error | 344 MB: refused at the header |
| an 80,000,000-byte attribute from `aa archive`, extracting | 380 MB | 250 MB (the attribute restored) |
| `deep10000.xip` / `deep20000` / `deep40000`, listing | 2.68 / 10.7 / 49.7 s | 0.01 s each |

- **Buffers within a budget (B1).** `AEAReadOptions.bufferBudget` (1 GiB by default as first written; now 64 MiB per core and at least 1 GiB, below) bounds the bytes every pool the
  engine sizes can take: the decoded blocks (writers' included), the decoders' read buffers, and a `pbz` stream's staging
  inside segments (which gets what the segments' buffers leave: their `bufferByteCount`). The computation is
  BytesCompressionAsync's `BlockBufferPool.sizing(…)`, the one place pool sizes are decided: over the budget, the held
  buffers (writers) come down first, to as many as fit beside one decoder (the plan's `writers ≤ budget / blockSize − 2`,
  read buffers counted); then the extra buffers; then the decoders, which the engine now runs as many of as the sizing
  kept. The extraction runs no more writers than the pool's `heldBuffers`. Never below one decoder, one writer, and the
  walk's buffers, so a 256 MiB-block archive still takes about 0.8 GiB listing (two buffers and a read buffer) and just
  over 1 GiB extracting. AEA root headers with segments over 256 MiB are refused (`aea` writes at most 268,435,456).
  - **Extra buffers before decoders, not after** (the plan had decoders first): an extra buffer only lets decoding run
    ahead of the consumer, and with one decoder the extra buffers buy nothing, while a decoder is the parallelism. With
    the plan's order, 128 MiB segments listed with one decoder and five extra buffers; this way six decoders and none,
    in the same 7 buffers. The listing of 256 MiB blocks is slower (one decoder: 8.3 s against 1.45 s): that's the
    memory bought.
  - **The walk's own buffers were missing from the minimum, a hang** (found by breaking the writers' cut: it didn't hang,
    which sent me looking). In blocks under 64 KiB (`aea -b 1k` makes 16 KiB segments), a large file compressed in
    pieces has 64 KiB chunks spanning up to five pieces, and Disk's planner keeps the first four (a bridge) until the
    fifth arrives; with one decoder, one writer, and no extra buffers (3 buffers: by the counts asked for, before this
    change too, or by a small budget) the decoder waited for a buffer while the walk waited for its segment. The engine's
    pools now count `consumerBuffers` (what the consumer holds while it waits: 1, or for NativeAEA's extraction walk
    `ExtractionSink.walkBuffers`, the pieces a chunk can span less one, at most 7; 1 for blocks of 64 KiB and up), and
    the budget never cuts them. The writers themselves aren't needed for liveness: with 6 writers in a pool of 3 the
    extraction finished.
  - **On the M3 Ultra the default cuts Xcode's counts.** With 16 MiB blocks the default counts take 594 MiB extracting
    here (10 decoders, 8 extra, 8 writers, read buffers counted) and 851 MiB on 16 cores, under 1 GiB; on 32 cores with
    24 writers they take 1,557 MiB, and a 1 GiB budget would leave 19 decoders and no extra buffers (listing: 31
    decoders). So the default became 64 MiB per active processor, at least 1 GiB (`AEAReadOptions.defaultBufferBudget`):
    1 GiB here, 2 GiB on 32 cores, keeping Xcode's counts on both (about 48 MiB a core). A flat 2 GiB was measured
    and rejected: 128 MiB segments listed at 2,023 MB on this Mac (2,157 MB before the budget). The measurements above
    are at 1 GiB, this Mac's default.
- **Metadata blobs refused at the header (B2).** `AEAExtractionOptions.maximumMetadataByteCount` (256 MiB by default:
  `aa archive` and `aa extract` carry an 80,000,000-byte attribute, so the review's 64 MiB would refuse what Apple writes)
  bounds an entry's last `XAT` and `ACL` together, checked in `parseHeader` where the sizes are read, so nothing of them is
  held (`invalidArchive("extended attributes and ACL of N bytes, over the limit of M")`). Listing and verifying hold no
  blobs and take any size. The sink's array is reserved once, at the first blob, from the declared sizes (doubling took
  the 80 MB attribute to 380 MB), and given back after an entry that took more than 1 MiB.
- **XAR's TOC in linear time (B3).** `XMLScanner` keeps the path as bytes, appends a name at the start tag, cuts back at
  the end tag (comparing the end tag's name with its bytes), and makes a `String` of it only up to 128 bytes (`""`
  past that, which no reader matches; the deepest the readers use is 51). The plist scanner in `XIP.swift` is the same
  type.
- **Times (B8).** A `T` field whose nanoseconds aren't below 10^9 is refused at parse, naming the field
  (`invalidArchive("MTM nanoseconds 1000000000")`); before, the entry was made and its `setattrlist` failed with `EINVAL`.

Tests (`ResourceLimitsTests`, `ResourceLimitsBulkTests`; BytesCompression's `BlockDecoderTests.poolsStayWithinTheBudget`
and `enginesDecodeWithinTheBudget`), each fix broken once: the budget ignored (`poolsStayWithinTheBudget` 64 issues, the
engine test 3, `extractsWithinTheBudget`'s peak buffers 4: pools of 23 where 3 were budgeted); `walkBuffers` returning 1
(`smallSegmentsExtractAtTheLeast`: both cases hit the one-minute limit, by the counts and by a zero budget); the segment
cap, the metadata limit, and the nanoseconds check removed (`segmentsAreAtMost256MiB`, `metadataIsBoundedAtTheHeader`,
`extractionRefusesMetadataOverTheLimit`, which then got "the stream ends inside an entry", and
`timesWithABillionNanosecondsAreRefused` fail); HEAD's scanner (`deepAndWideTOCsScanInLinearTime` past its one-minute
limit, killed after three; `scannerEventsMatchAReferenceParser`, Foundation's `XMLParser` as the reference on a TOC laid
out as Xcode's, passes on both, as it should). The bulk tests extract `aa archive -b 64m` blocks (a 150 MB file across
three) with the default budget, and `aa`'s 80 MB attribute.

Instructions (p50, `Tools/bench-table NativeAEA fix-A4-after fix-B-aea-after --metric '[Ii]nstructions'`, 3
significant digits): flat, as they should be (16 MiB segments fit the budget here, so no count changed; `parseHeader`'s
new checks are in its out-of-line path for uncommon fields). Mallocs unchanged but the extraction rows' usual ±4.

| Benchmark | `fix-A4-after` | `fix-B-aea-after` | Change |
|---|---:|---:|---:|
| List (decode, verify, parse): synthetic | 272 G | 272 G | 0.0% |
| Extract: synthetic: none | 304 G | 303 G | −0.3% |
| Extract: synthetic: lzfse | 545 G | 545 G | 0.0% |
| Extract: synthetic: archived | 413 G | 413 G | 0.0% |
| Extract: synthetic: archived: progress | 412 G | 412 G | 0.0% |
| Decode segment 0: synthetic: bytes (no engine) | 1,191 M | 1,190 M | −0.1% |
| Open and verify: synthetic | 1,876 K | 1,876 K | 0.0% |
| Parse headers: synthetic segment 0 | 65 K | 65 K | 0.0% |

## 2026-11-24: stops that can't hang, failures in block order, one source per initializer (fix plan A4; baselines `fix-A-before` → `fix-A4-after`, M1 Max, under load)

The review's §1.4, §1.5, §3.2, §3.11, and its "minor" failure-order finding, in BytesCompressionAsync's engine and this
package's stages (design: [BytesCompression/ARCHITECTURE.md](../BytesCompression/ARCHITECTURE.md) §3; here §4).

- **The hang (§1.4).** A `pbz` stream inside AEA segments whose blocks span more segments than are in flight (`aa -b` of
  32 MiB or more; the review's `big.aea`: 64 MiB blocks): when the walk ended early (its own error, here "no entry
  magic"), the block stream's `stop(nil)` passed `nil` to the segments, which stopped their decoders without waking
  their one consumer, the block stream's producer, waiting in the middle of a block for a segment no decoder would now
  decode. Listing, verifying, and extracting `big.aea` timed out (`gtimeout 20`: exit 124); now each ends with the
  walker's error in 0.01–0.13 s at 1, 2, 8, and 24 decoder threads (release `nunarchiver`), and `-o` decrypts it.
  `stop(_:)` now passes `failure ?? .cancelled` upstream, and `stop(nil)` wakes the engine's own waiting consumer with
  `.cancelled`, which clients never see (`withDecoding` returns the consumer's result; the stop comes after it).
- **Slices of an upstream (§1.5)** can't be written: each source is its own initializer, constrained by what it asks of
  the stage (`IndexedBlockStage`, `BlockReadingStage`, `UpstreamBlocks`), and no stage requirement traps by default.
- **`AEASegmentStage` has no `decode` of its own (§3.11):** the engine's reading flow with hooks (`storedBytes` from the
  mapping, MAC and decryption in `prepare`, the checksum in `verify`) covers every case its override did. Pools are
  sized in one place (`BlockBufferPool.sized`), `payload` and `decrypt` read theirs from the engine; the payload keeps its
  deferred tail (`heldUntilActivated: 1`).
- **Failures in block order.** The error was the first in time (it could vary run to run); now it's the lowest failing
  block's, after the blocks before it (as a sequential decoder), and a `pbz` block is named as one:
  `blockDecompressionFailed(block:_:)`, "block N failed to decompress" (an `.aar` block's read "segment N").

Tests (each broken once to see it fail): BytesCompression's `BlockDecoderStopTests` (the `big.aea` shape in memory: 512 KiB
blocks in 4 KiB upstream blocks, the consumer stopping before any block, after one, with its own error, and a block
failing, at 1, 2, 8 decoders: every pool's buffers back. With `stop(nil)` waking nobody, `stopWakesAWaitingConsumer`
failed; with `nil` passed upstream too, 8 of 12 cases hit the one-minute limit. With failures first in time, both order
tests failed), `BlockDecoderTests.readingStageHooks` (read or mapped, masked or not); here
`CancellationTests.aWalkFailingInsideALargeBlockEnds` (2 MiB stored `pbz` blocks in 64 KiB segments, an archive then
bytes that aren't one: listing, extracting, verifying at 1, 2, 8 decoders; on the old stop all three hit the time limit),
`AppleArchiveFileTests.corruptBlocksFailCleanly` (the corrupted block's own `blockDecompressionFailed`, in an `.aar` and
inside AEA segments), `FormatTests.detectsTampering` (without MACs, segment 2's error every time).

Specialization: `Tools/calls --target NativeAEA NativeAEA '.*' --callee 'swift_getGenericMetadata|witness' --sum` has no
generic metadata calls before or after; `AEAError`'s witness-table accessor call sites 324 → 321 (the override's gone),
and one new site each for `AEASegmentStage` and `ArchiveFileStage`, in their conformances' witness-table instantiation
(`BlockReadingStage`'s base conformance), not in code that runs per block.

Instructions (p50, `Tools/bench-table NativeAEA fix-A-before fix-A4-after --metric Instructions`, 3 significant digits;
mallocs unchanged but `Extract: archived`'s 434 → 438, within its run-to-run spread):

| Benchmark | `fix-A-before` | `fix-A4-after` | Change |
|---|---:|---:|---:|
| List (decode, verify, parse): synthetic | 272 G | 272 G | 0.0% |
| Extract: synthetic: none | 303 G | 304 G | +0.3% |
| Extract: synthetic: lzfse | 545 G | 545 G | 0.0% |
| Extract: synthetic: archived | 412 G | 413 G | +0.2% |
| Extract: synthetic: archived: progress | 413 G | 412 G | −0.2% |
| Decode segment 0: synthetic: bytes (no engine) | 1,190 M | 1,191 M | +0.1% |
| Open and verify: synthetic | 1,876 K | 1,876 K | 0.0% |

Flat: the Extract rows count the kernel's instructions too and move ±0.3% either way, and the row that doesn't use the
engine moved as much.

## 2026-11-23, stage 3: blob sizes that trapped in total; the input-conversion sweep

**The trap.** Each Apple Archive blob field's size (`A`, `B`, `C` subtypes: `DAT`, `XAT`, `ACL`, any key) was bounded
below 2^62, but the header's total wasn't: `entry.blobByteCount += count` with three `XATC` blobs of 2^62 − 1 overflowed
(signal 5, confirmed by the new test before the fix), and two of them made the walker's `position + entry.blobByteCount`
overflow. A plain or `pbz` `.aar` has no authentication, so any `.aar` (and `AppleArchive.parseHeader`) reached it; an
`.aea`'s stream only with its key. The total is now kept below 2^62 as each size is (`addBlob`: `count < (1 << 62) −
blobByteCount`, else `.invalidArchive("blob sizes")`), so the walker's position plus it can't overflow either. Test:
`FormatTests.blobSizesAreBoundedInTotal` (three of 2^62 − 1, a total of exactly 2^62 two ways: refused; a total of
2^62 − 1: accepted).

**The sweep, NativeAEA and what it hands Disk** (the root header, cluster and segment headers, Apple Archive fields, XAR's
TOC numbers, cpio, pbzx, WKMS' JSON): the root header's sizes `< 1 << 62` and segment size `< 1 << 31`, XAR integers of at
most 18 digits, cpio's octal fields (6 digits, or 11 for times and sizes, converted with `exactly:`; the mode fixed earlier),
`@BinaryRecord` fields (converted with `exactly:`), `truncatingIfNeeded:` for wide `UID8`/`MOD8` values on purpose, and
Disk's widening of times and modes. Reachable beyond the trap above, not conversions, reported for later: a root header's
segment size up to 2^31 − 1 sizes every block buffer pool (about 2 GiB per buffer; needs the archive's key, so profile 3's
recipients' public key suffices); `XAT`/`ACL` blobs are gathered whole in memory (any size a `pbz` stream expands to); XAR's
TOC scanner rebuilds the joined path per element (quadratic in nesting depth, before the TOC checksum); X.509's
duplicate-extension check is quadratic past 16 extensions (BytesCrypto, before any signature check); `MTM`/`CTM`
nanoseconds aren't checked below 10^9 (the kernel then refuses the entry's times). Theoretical (would need more than 2^31
or 2^32 of something in memory or on disk): `UInt32(cluster)`, Disk's `acl_init(Int32(count))`.

## 2026-11-23, latest: the decoding engine moved to BytesCompression (baselines `unify-before` → `unify-after`, M1 Max)

`SegmentStream`, `BlockStream`, `SegmentBufferPool`, `SegmentCodec`, and `PBZ` are BytesCompressionAsync's
`ParallelBlockDecoder<Stage>` and `BlockBufferPool`, and BytesCompression's `PBZ` and `AppleArchiveCompression` (was
`AEACompression`) now, one engine for segments and `pbz` blocks; what's AEA's stayed: `AEASegmentStage` (read or map,
MAC, decrypt, checksum around the engine's decode), `ArchiveFileStage`, `AEAPayload`, the walkers. `AEAError` composes
the engine's errors (`decompressionFailed(segment:_:)` carries the `BytesError` now). Instructions equal on every row
(List 272 G, Extract 303–546 G, Decode segment 0 1,191 → 1,190 M), mallocs within their run-to-run spread; the engine is
specialized in this module (no generic dispatch per block). Library 5,151 → 4,278 lines. The record, the design, and
the table: [BytesCompression/RESULTS.md](../BytesCompression/RESULTS.md) (2026-11-23, later) and
[ARCHITECTURE.md](../BytesCompression/ARCHITECTURE.md); this package's ARCHITECTURE.md §4–5 name the new types.

## 2026-11-23, later: spans from the pool, not pointers (baselines `safe-arch-before` → `safe-arch-after`, M1 Max, under load)

The survey's "safe now at no cost" list, NativeAEA's part (Writeups/Library-Survey-2026-11-23.md, "Unsafe code"). Lines
with `unsafe` in the sources: 89 → 41; the walkers, the extraction and listing sinks, `Decrypt`, `Payload`, and `XIP`
have none left.

- **The pool hands out spans.** `SegmentBufferPool.bytes(_:at:count:)` (a `RawSpan` borrowing the pool, the range
  checked against the buffer, carry region included), `withMutableBytes(_:at:count:_:)`, and `carry(_:from:at:to:)`
  (the partial header copied into the next buffer's carry region) hold the pool's three `unsafe` lines. The caller still
  holds a reference to the buffer while it reads: that part of the contract is the pool's, as before.
- **The sink protocol takes spans**: `entry(_:header: RawSpan, buffer:)`, `data(_: RawSpan, offset:fileOffset:buffer:segment:)`
  (the walker passes the offset from the segment base, so the sink no longer subtracts pointers), `metadata(_:_: RawSpan,
  offset:)`. `ArchiveWalker` and `CpioWalker` read headers, names, and link targets from them; `Cpio.parseHeader` and
  `entryHeader` take spans (the parser reads `extracting(0..<76)`: without the constant count it ran 489 instructions
  against 284).
- **The current path is an array** of `PATH_MAX` bytes (copied with `MutableSpan.copyBytes`, Bytes'), bound to a local
  to plan, as the `RawStorage` was. Appending into an emptied array instead put an out-of-line `Array.append` and an
  extra uniqueness check in `entry`; `withOutputRawSpan` an out-of-line closure.
- **Guarded loads**: `Murmur64`'s word loop on checked `load` compiles to the same machine code (in a probe LLVM merged
  the checked and unchecked functions; in situ `Murmur64.hash` is unchanged); the checksum's bytes are a `bitCast` to
  `InlineArray<8, UInt8>`; `PBZ.compression`/`isAppleArchive` take spans (one 32-bit load); the header-info decrypt is
  `_mutatingExtracting` of the array's span; `ContentCheck` reads into a `[UInt8]` through Disk's `read(at:count:into:)`.
- Tests and benchmarks: the header parses in `AllocationTests`, `FormatTests`, and the benchmarks' segment walk use
  `extracting` on the array's span.

Codegen against HEAD's release object: the 47 walker specializations grew 2,883 instructions in all (at most 185 in one),
the bounds checks of `pool.bytes`, about a dozen compares per entry; `ExtractionSink.entry` 721 → 847 (48 calls against
40, the new ones on error and copy-on-write paths but one uniqueness check). Left: the decoders' disjoint regions of a
buffer (`SegmentStream`, `BlockStream`, `SegmentCodec.decode`), the two `@unchecked Sendable` streams, `AEAKeys`'
`StaticString` loop (features the language lacks).

| Row | before | after |
|---|---:|---:|
| List (decode, verify, parse): synthetic: bytes | 272 G | 272 G |
| Extract: synthetic: none | 303 G | 303 G |
| Extract: synthetic: archived | 413 G | 413 G |
| Decode segment 0: synthetic: bytes (0 mallocs) | 1,191 M | 1,191 M |
| Open and verify: synthetic | 1.90 M | 1.90 M |
| Parse headers: synthetic segment 0 (0 mallocs) | 64 K | 64 K |

Mallocs: the threaded extraction rows vary between samples (the archived row read 447–679 before the change and 679
after in the first run, 446 in the second); the single-threaded rows are unchanged. Tests: 67 in 14 suites, no warnings.

## 2026-11-23, later: a cpio mode that trapped (the safe-API review's fuzzing)

The adversarial review of the safe-API conversions fuzzed the cpio walker (3,000 mutated trees at 17 slice sizes) and
found a trap the conversions didn't cause: odc's mode field is six octal digits (up to 0o777777) and `Cpio.type`
converted it to the 16-bit `mode_t` with a checked conversion, so a mode like 0o400644 ended the process. A `.xip`'s
content is walked while its SHA-1 is still being computed, so tampered content reaches the walker first, under every
signature check. The header parser now rejects a mode wider than 16 bits as `.invalidArchive`, and `Cpio.type`
truncates, so no caller can trap. `CpioHeaderTests` checks 0o400644, 0o200000, and 0o777777 are refused and
0o177777 parses.

## 2026-11-23: explicit closes, a wrong key by its own case, composed errors (M1 Max)

The survey's bugs, NativeAEA's part (Disk/RESULTS.md has the design):

- **The archive's file closes when reading ends, not when the archive object goes.** `AEAArchive`, `XIPArchive`, and
  `AppleArchiveFile` hold an `InputFile` and have `close()`; a failed `init` closes it before throwing; `profile(at:)`,
  `prologue(at:)`, and `ArchiveKind(detecting:)` close theirs at once. An extraction's own destination (opened or
  reopened for it) closes as soon as Disk's extraction returns; `decrypt(to:)` closes its output after the last write
  and reports `close`'s error. Every suite runs with `.diskLifetimes` (67 tests; about 70 test sites now close what
  they open); it found no library leak, and one false positive (a shared fixture's directory charged to the test that
  made it, now made outside the record).
- **`AEAError.incorrectKey(what)`** (the root header's MAC on an encrypted profile, or the encrypted signature's): what
  a wrong key or password fails first. The app asked for the key again by matching `"(wrong key?)"` at the end of an
  `.authenticationFailed` message; it matches the case now. `rejectsWrongKeys` checks the case for profiles 1 and 5.
- **Composed errors:** the segments' content source can't fail (`Failure = Never`), so Disk's composed
  `ExtractionError<AEAError, Never>` adds nothing to map; `AEAError(DiskError)` lost its `.source` unwrapping and
  `CancellationReporting` (gone from Disk); `AEAStatistics.unquarantinedItems` reports items on volumes without
  extended attributes.

## 2026-11-22, late: Disk's settings inside the options, `ArchiveKind`, input by reads (baselines `pass2-old-{1,2}` → `pass2-new-{1,2}`, M1 Max)

HEAD (425420e) against the working tree, two interleaved rounds of the whole suite on an otherwise idle machine.

- **`AEAExtractionOptions.disk`** is Disk's `ExtractionSettings` itself (writers, file-system width, progress, timings)
  instead of four copies of its fields; `restoresOwnership` and `copiesQuarantine` follow Disk's Boolean names.
  `ExtractionReport`'s timings use Disk's `ExtractionPhase` and `WriterWork` keys.
- **`ArchiveKind`**: a file's format from its first four bytes (ZIP, AEA, Apple Archive, XAR), then its extension.
  `nunarchiver` switches on it (a ZIP is sent to `nunzip`), and the app's own format enum is gone.
- **The segment pool's reference counts** are one `RelaxedCounters` instead of one `RelaxedCounter` object per buffer.
- `NonisolatedNonsendingByDefault` in the test and benchmark targets, as in the library.

| Benchmark | Old → new, both rounds |
|---|---|
| Extract: synthetic (none / archived / archived, progress / lzfse) | mallocs 377–486 → 341–454 (−30 to −36: the pool's counters and Disk's 11); instructions +2.1 to +4.1%; time −1.5 to −3.7% (lzfse +0.7 / −1.6%) |
| List (decode, verify, parse): synthetic | 260 → 272 G (+4.6%); 3.71 → 3.62 / 3.71 → 3.55 s |
| Decode segment 0: synthetic: bytes | 1.13 → 1.19 G (+5.2%); 121 → 118 / 123 → 118 ms |
| Open and verify; parse headers; make segment decoder | instructions 0 to −1.6%, times within ±5% |
| Peak resident memory | unchanged (1.44–1.46 GB extracting) |

The synthetic archive's segments are LZMA (Xcode's settings), so the instruction rise and the time gain are Bytes'
LZMA change (Bytes' RESULTS.md, same date: more instructions, fewer cycles).

**`--input read` against `mapped`** (`nunarchiver` extracting the synthetic archive, five alternating rounds,
`/usr/bin/time -l`): read 5.59–5.82 s, mapped 5.67–5.88 s (means 5.71 and 5.74); peak memory footprint read 541–544 MB,
mapped 488–489 MB (−53 MB). The default stays `read`: no time to gain, and a mapping turns a file truncated while it's
read into SIGBUS for the whole process (the app expands several archives at once). The footprint difference is the
decoders' read buffers, each kept resident to `RawStorage.residentFloor` (2 MiB) between uses; mapped pages are clean
and file-backed, outside the footprint.

## 2026-11-22, evening: allocations in an extraction, traced (baseline `alloc-new-1` against `unify-new-{1,2}`, M1 Max)

**Method.** `Tools/allocations` (Instruments) gives counts by size class, but most responsible callers came back as
truncated stacks. What attributed them: LLDB breakpoints on `swift_slowAlloc`, `malloc`, `malloc_type_malloc`, `calloc`,
and `realloc` (`breakpoint command add` → `bt 14; continue`), the release `nunarchiver-debuggable` extracting the
synthetic archive (189 segments, 30,363 entries, 30,000 files, 28 over a segment; about 40 s under the debugger), then
each stop grouped by its first frame in this code (an allocation through `swift_slowAlloc` stops twice: the inner
`malloc` stop is dropped). A conditional breakpoint (`-c '$x0 > 1000000'`) lists the large ones alone.

**What it found.** 7,364 heap allocations in the whole process (3,697 stops after dropping inner ones), none per file:
argument parsing, the runtime's metadata caches, and process start make about 2,800. Every allocation over 1 MB is a
buffer, made once (each decoder's read buffer, each writer's staging and compression output, the pool, the job queue).
Two grew with the data:

- **A heap box per segment** (185 of 189) in `SegmentStream.decode`: a 32-byte `swift_allocObject` holding the local
  `var stored: UnsafeRawBufferPointer`, which was assigned in branches and borrowed by `RawSpan`s. Two constants, each set
  once on every path, need no box (`BlockStream`'s decode already used a `let`).
- **Two arrays per bridged piece** in Disk (a large file's piece whose first chunk starts in the piece before: one per
  segment boundary inside a large file here, 92–176 depending on timing): the job's `Bridge.parts` and the writer's
  `bridgeBases`. Disk's RESULTS.md, same date.

What stays is sized by the operation's shape, not its data: each decoder's task, read buffer, and LZMA2 state (made on
its first segment); each writer's task, scratch, and encoder workspaces (on first use); the task allocator's slabs as
each task's async stack first deepens; the pool and one `RelaxedCounter` per buffer; Disk's context, queue, and
large-file slots (reused: 14 slots for 28 large files); the passes after the walk. Pipeline allocations in the trace:
796 → 542; the process: 3,697 → 3,350.

| Benchmark (synthetic) | Mallocs `unify-new-1`, `-2` → `alloc-new-1` | Instructions | Peak memory |
|---|---|---|---|
| Extract: archived | 822, 815 → 476 (−42%) | 401 G, unchanged | 1,454 → 1,458 MB |
| Extract: archived, progress | 822, 822 → 477 (−42%) | 401 G, unchanged | 1,453 → 1,458 MB |
| Extract: lzfse | 827, 834 → 486 (−41%) | 533–534 G, unchanged | 1,455 → 1,460 MB |
| Extract: none | 561, 559 → 378 (−33%) | 291 G, unchanged | 1,439 → 1,442 MB |
| List, decode, open, parse rows | unchanged | unchanged | unchanged |

Times were within the runs' spread (−1 to −5%, one run). The benchmark's malloc counter sees fewer allocations than the
trace (about 480 against 3,350), but the same ones went. That also accounts for the earlier "13–24 more mallocs than
HEAD" (the section below): the extraction is now 330–350 below HEAD's count.

**A full disk looks like a regression.** NativeZip's rows run right after read +7–8 M instructions per 32 MB extraction
(every codec, so the writing side) and the 8-archive row 3–5x slower. The volume was 98% full, with `mediaanalysisd` and
`corespotlightd` each using a core. With 20 GB of this session's scratch trees removed (39 GiB free), an interleaved
control (the current tree with only `Bridge` reverted: `jobsz-ctl-{1,2}` against `jobsz-cur-{1,2}`, NativeZip's
baselines) read 174–177 M against 174–175 M, the same as before the change. Check free space before believing a
kernel-heavy row.

## 2026-11-22, later: the cleanups (baselines `unify-old-{1,2}` → `unify-new-{1,2}`, M1 Max)

HEAD (5f28068) against the cleanups, two interleaved rounds on an otherwise idle machine, the synthetic archive. In
NativeAEA: segments decode through one `Decompressor` (`SegmentCodec`, no per-format decoders or Compression backend);
WKMS's JSON has its own reader on Bytes; every read goes through Disk's `InputFile`; `extract(into: Destination)`;
`AEAError.disk(DiskError)` replaces `.fileSystem`; `MonotonicClock` and `RelaxedCounter` from BytesAsync; nunarchiver's
progress from `ExtractionProgress.read()`, its work started with `withPriority`.

| Benchmark | Instructions | Mallocs old → new | Time, round 1 / round 2 |
|---|---|---|---|
| Decode segment 0: bytes (system: the Compression reference) | 1.13 G (929 M), 0 to +0.1% | 0 | +0.8% / 0 |
| Make segment decoder: bytes | 75 K, 0 | 2 → 2 | |
| Parse headers: segment 0 | 63 K, 0 | 0 | |
| Open and verify | 1.91 → 1.88–1.90 M (−0.6 to −1.6%) | 30 → 30 | +2.9% / +1.7% (0.17 ms) |
| List (decode, verify, parse) | 260 G, 0 | 31.0 K → 31.0 K | −0.7% / +1.1% |
| Extract: archived / archived, progress | 401 G, 0 to +0.2% | 802–806 → 815–822 | +0.8 / −3.3%; +3.6 / +1.0% |
| Extract: lzfse | 533–534 G, 0 | 810 → 827–834 | +3.3% / −3.8% |
| Extract: none | 291 G, 0 | 539–540 → 559–561 | −0.9% / −1.0% |

Instructions and times didn't change: the decoders were BytesCompression's before too, and the moves to Disk and
BytesAsync were moves. One thing is measured and not explained: every extraction makes 13–24 more mallocs (about
+2–4% of ~800, steady in both rounds; nothing in 6 seconds of time). It's on the writing side: listing, which decodes,
verifies, and parses the same segments, kept its 31,000 exactly; `SegmentCodec`'s `Decompressor` and `LZFSEDecoder`
make the same allocations, constructed (2 blocks each) and decoding (the same `malloc` calls under `Tools/runtime-count`
for 1 and 3 decodes); and NativeZip's extractions through the same Disk code kept theirs exactly. Next step if it
matters: `Tools/allocations` on the extraction, both trees.

## 2026-11-22: every format in Swift, every file through Disk (baselines `aeanative-old-{1,2}` → `aeanative-new-{1,2}`, M1 Max)

- **No system decoders:** `SegmentDecoderBackend` (`.bytes`/`.system`), `AEAReadOptions.decoder`, nunarchiver's
  `--decoder`, the `SegmentDecoding` SPI, and `import Compression` are gone; every compression (LZMA/xz, LZFSE, LZVN,
  LZ4 raw and `bv41`, LZBITMAP, LZRAVEN, zlib) decodes with BytesCompression. WKMS's auth-data JSON is read by a strict
  reader on Bytes (`JSON.swift`: an object of string members, every escape, surrogate pairs) instead of `JSONDecoder`.
  The audit found no other system parser (XAR TOC and xip `Metadata` use `XMLScanner`, PEM/DER BytesCrypto, Base64
  BytesBase64).
- **Every read through Disk:** Disk's new `InputFile` (`open` with `O_CLOEXEC`, `count`, full `pread`s with EINTR
  retried and `.endOfFile` for short reads, `contents(of:maximumCount:)` for key files, `map(access:)`) replaces the
  archive readers' own `FileDescriptor` loops (`AEAArchive`, `XIPArchive`, `AppleArchiveFile`, `prologue(at:)`,
  BlockStream's file input, `storedBytes`) and Foundation's `Data(contentsOf:)` for key files (library and
  nunarchiver: `--sign-pub`, `--key-file`, `--recipient-priv`, `--password-file`, `--fcs-key`; `/dev/stdin` works).
  New `FilePath` overloads of `publicKey(contentsOf:)` and `recipientPrivateKey(contentsOf:)`. Syscalls verifying a pbz
  `.aar`: `pread` 23 → 24 (the magic sniff, was a `read`), `lseek` 2 → 0, `open` 8 → 6; the data path's reads unchanged.
- The `Decode segment 0`/`Make segment decoder` rows now decode in the benchmark target (`SegmentDecoder.swift`, the
  same thin wrapper over BytesCompression's decoders); the `system` rows are Compression through BytesReferenceCodecs.
  `List …: system` was removed (no whole-pipeline reference without the backend).

HEAD (`5f28068`) and the new code, interleaved, the same benchmark sources; instructions exact, times p50:

| Benchmark | Instructions old → new | Time old → new | Mallocs |
|---|---|---|---|
| Open and verify: synthetic | 1,901 K → 1,874 K (−1.4%) | 175 → 172 µs | 30 → 30 |
| List (decode, verify, parse): synthetic | 260 G → 260 G | 3.83 → 3.69 s | 31 K |
| Extract: synthetic: archived | 401.5 G → 401 G | 5.85 → 5.96 s (file system, ±20%) | 812 → 800 |
| Extract: synthetic: lzfse | 534 G → 534 G | 6.86 → 7.01 s (file system) | 822 → 806 |
| Extract: synthetic: none | 291 G → 290.5 G | 4.55 → 4.46 s | 549 → 542 |
| Decode segment 0 (bytes / Compression) | 1,132 M / 929 M, unchanged | 121 / 133 ms | 0 |

Nothing measurable changed, which is the point: the formats were already decoded by Bytes by default, and the reads
are per header and per block. `MetadataTests.restoresMetadataAsAppleDoes` fails in sessions whose terminal app is
quarantined (provenance tracking): `aa extract` run from them writes a fresh `com.apple.quarantine` instead of the
archive's, and every file gets `com.apple.provenance`. NativeAEA's output is right; the test's reference isn't.

## 2026-11-21 (later): Archive Utility's folder and a `.xip`'s directory times, as options; keys for an app (baselines `cleanup-after` → `v1-after`)

Nunarchiver's output was compared with Archive Utility's, item by item (corpus, method, and the table by archive:
Disk/RESULTS.md, same date). Xcode's `.aea` already matched in all 167,541 items, extended attributes' stored bytes
included, as did plain `.aar` archives of one item. Two things differed, and each is an `AEAExtractionOptions` field,
off by default so the command line still extracts as `aa extract` and `xip --expand` do:

- **`restoresDestinationMetadata`**: an archive `aa archive -d DIR` makes has an entry for its root. Archive Utility
  gives the folder it makes that entry's mode and time (0755 and the directory's own time, where its folders are
  otherwise 0700 and new); `aa extract` leaves the destination alone, and so did the sink. With the option, the entry
  is planned like any directory (Disk sets the destination's mode in its directory pass: Disk/RESULTS.md).
- **`restoresXIPDirectoryTimes`**: a `.xip`'s cpio stream records every directory's time. `xip --expand` applies none.
  Archive Utility applies them before it writes the files, so they survive only where nothing is written afterwards:
  in Xcode 27.3's xip, 1,877 of 30,068 directories (1,876 of the 1,886 that hold only directories, and 1 of the 28,182
  holding a file or a link; found by classifying every directory of its expansion by what it holds). With the
  option, all 30,068 get their time, in Disk's directory pass, after the hard links. The app sets it: against Archive
  Utility's expansion, the 28,191 directories it left with the extraction's time are the only differences in 167,521
  items (files' contents, modes, times, hard-link groups, `decmpfs` attributes and forks, and links all equal;
  neither quarantines anything from a `.xip`; links keep the extraction's time in both).

For an app that asks for keys:

- `AEAArchive.profile(at:)`: the profile from the file's first 12 bytes, with no key, so the app knows whether to ask
  for a password (5), a symmetric key (1, 2), or nothing (0) before opening.
- `AEASigningKey.publicKey(text:)`: a signer's public key as a text field holds it (a PEM with or without its line
  breaks, or the X9.63 point in hex or `base64:`).

An archive `aea encrypt -profile 0 -sign-priv KEY` makes has no certificate chain: opening it throws
`untrustedSigningKey("no certificate chain in the auth data")`, and the app asks for the signer's public key. Archive
Utility fails on it ("Error 22 - Invalid argument"; its log: `AEAAuthInfo.init found 0 entries in auth data`, `Main
key derivation failed`): it takes the signer only from the auth data, as Xcode's archive supplies it.

**Xcode's archives, in the app and on the command line** (M3 Ultra, one run after another, a machine also running
other sessions; times from the app's log line and `nunarchiver`'s wall clock):

| | Archive Utility | Nunarchiver (Release) | `nunarchiver` |
|---|---|---|---|
| `Xcode_27.3_beta.xip` (167,521 items, 9.57 GB written) | 59 s | 10.3 s, 10.3 s (10.5 s in the comparison run) | 10.6 s, 9.8 s |
| `Xcode_27.3_beta_2.aea` (167,541 items, 10.43 GB written) | 103 s | 10.0 s | |

The app's xip runs set 30,068 directory times that the command line's don't, at no cost that shows (earlier: app
10.4–13.1 s, CLI 10.6–13.9 s). Archive Utility's times are `open -W` around the whole run, including its launch.

**Benchmarks** (`cleanup-after` → `v1-after`, one run): nothing measured changed (the options are off).

| Benchmark | Instructions | Mallocs |
|---|---|---|
| Extract: synthetic: archived | 400 G → 401 G | 1,398 → 1,395 |
| Extract: synthetic: lzfse | 533 G → 533 G | 1,416 → 1,422 |
| Extract: synthetic: none | 291 G → 292 G | 965 → 961 |
| List (decode, verify, parse): synthetic: bytes | 260 G → 260 G | 31 K → 31 K |
| Open and verify: synthetic | 1,886 K → 1,886 K | 30 → 30 |

**Tests**: 59 tests in 12 suites (was 55 in 11). New, `ArchiveUtilityOptionsTests`: the root entry setting a 0700
destination's mode and time, with the option and without; a xip's directories (holding files, a link, hard links)
getting their times, with and without; the profile read without a key for profiles 0, 1, and 5, and a file that
isn't an archive; public keys from text in five forms, and four that aren't keys.

## 2026-11-21: shared primitives, mapping, and output file (baselines `fu-after` → `cleanup-after`; `nunarchiver` before and after)

The last pass before the app: what this package had in common with Disk and NativeZip now has one implementation,
in Bytes, BytesAsync, or Disk. `Buffers.swift` 468 → 170 lines (only `SegmentBufferPool` left).

| Was here | Now | |
|---|---|---|
| `RawStorage` (and its `reuse`/`giveBack`) | Bytes' `RawStorage` | word for word Disk's copy too |
| `Continuation`, `suspend`, `WaiterQueue` | BytesAsync's `Continuation`, `withContinuation`, `WaiterQueue` | the same again |
| `JobQueue<Job>` (the block stream's) | BytesAsync's `AsyncQueue<Element>` | its `pushWaitNanoseconds`, read by nobody, dropped |
| `RawMapping` (`--input mapped`) | Disk's `MappedFile` (`access: .sequential`) | NativeZip's `MappedFile` was the same thing |
| `open` + a `pwrite` loop in `decrypt(to:)` | Disk's `OutputFile` | the loop was a copy of Disk's `writeFully`; errors map as before (`AEAError(DiskError)`) |

**Left here, and why:** `SegmentBufferPool` (its carry regions, reference counts, and `activateAll` are this
pipeline's; BytesAsync's `AsyncIndexPool` is its free list without them); `AtomicCounter` (three lines); the slot rings
and consumer waits of `SegmentStream` and `BlockStream`; `AEAArchive.readFully` (one `pread` loop on swift-system's
`FileDescriptor`, shared by every reader here, with this format's `truncated` at end of file: a Disk type would only
wrap it); timing with `DispatchTime` (a one-liner; Disk's clock is another).

**Measured.** The baseline for "before" is `fu-after` (yesterday's final code, which is today's before; the
`cleanup-before` run for this package was lost to an edit made while its benchmark targets were still building: see
AGENTS.md). Counts are firm; times were taken under load.

| Synthetic archive (`fu-after` → `cleanup-after`) | Instructions | Mallocs |
|---|---|---|
| Extract: archived | 402 → 400 G | 1,394 → 1,398 | |
| Extract: archived: progress | 403 → 401 G | 1,402 → 1,403 | |
| Extract: lzfse | 535 → 533 G | 1,422 → 1,416 | |
| Extract: none | 292 → 291 G | 963 → 965 | |
| Decode segment 0: bytes / system (against `aea-2`) | 1,132 M / 929 M, both unchanged | 0 |

On Xcode's archives, the binary built before the pass against the one after, back to back (`/usr/bin/time -l`; an
interposer counting file-system calls on the extractions):

| | Before | After |
|---|---|---|
| `.xip` 27.2 RC, extract | 1,328.06 G instructions, 522,413 calls, 10.7 s | 1,328.76 G (+0.05%), 522,413 calls, 10.8 s |
| `.aea` 27.3 beta 2, extract (quarantined) | 991.6 G, 780,239 calls, 11.7 s | 987.3 G (−0.4%), 780,239 calls, 10.5 s |
| `.xip`, list (`-l`: block stream, `AsyncQueue`), two rounds | 429.26, 428.52 G | 428.52, 428.52 G |
| `.aea`, verify | 485.71 G | 484.90 G |
| `.aea`, decrypt to a file (`OutputFile`) | 490.09 G, 2.80 s | 490.11 G, 2.78 s; the 10,464,202,071-byte files identical |

**Same trees.** Every item of both extractions compared as on 2026-11-20 (type, mode, flags, owner, size, hard-link
group, link target, SHA-256 of the contents, and of every extended attribute read raw, `com.apple.decmpfs` and
`com.apple.ResourceFork` included): the `.aea`'s 167,541 items identical (modification times aside: the archive has
none); the `.xip`'s 167,192 identical, files' modification times included (its directories' and links' times are each
run's own, before and after alike).

**Disk changes that reach this package** (Disk/RESULTS.md, 2026-11-21): a parent directory an archive doesn't list now
gets the quarantine too (Xcode's archives list every directory: no call changed above), and a directory listed after
something made it, or already there, gets its entry's mode.

`swift test`: 55 pass; `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: 55 pass. A build
from scratch with tests has no warnings.

## 2026-11-20 (follow-ups): Disk's fixes for this package's proposals (baselines `fu-before` → `fu-after`)

Disk took the three proposals below (Disk/RESULTS.md, "follow-ups"), and the workarounds went: `Extraction.swift` 621 →
589 lines (39 removed, 7 added).

- **Bridged pieces' bytes are counted** by Disk now, so the sink's `uncountedBytes` (left out of the exact total) is
  gone, and `reportsProgress` checks the exact total is every file's bytes in both modes (it was below them with
  `archived` and 16 KiB segments).
- **`LargeFileToken.entry`** replaces the `Mirror` read (`ExtractionSink.reflect`, and the `largeFileCompressed` flag
  only the workaround needed).
- **`fchflags` for flags alone.** Xcode's `.aea` (27.3 beta 2, `--no-quarantine`), the binary before these changes
  against after, interleaved (7 rounds; an interposer counting the file-system calls):

  | | Before | After |
  |---|---|---|
  | Instructions | 956.5, 959.1, 958.1, 955.1, 961.2, 959.4, 958.9 G | 953.2, 946.7, 947.4, 946.9, 947.3, 944.4, 944.2 G |
  | Wall (s), loaded | 8.33, 9.63, 9.57, 9.14, 9.33, 9.32, 8.82 | 9.98, 10.98, 10.92, 10.08, 8.47, 9.26, 9.15 |
  | Calls | 620,272: 125,890 `fsetattrlist` | 620,272: 112,922 `fchflags`, 12,968 `fsetattrlist` |

  Instructions are back to before the migration (949–951 G; medians now 946.9 against 958.9 G). The wall times'
  difference is the order: in rounds 2–4 (old first) I was building in parallel; rounds 5–7 ran new first with nothing
  of mine running, and read 8.47–9.26 against 8.82–9.33 s. The `.xip` (every file has times) makes the same 522,413
  calls either way, 1,326.0 against 1,327.0 G.
- **Disk's setup is lazy** (writers' scratch and each of its buffers, the job ring, large-file slots): the synthetic
  archive's extractions lost 1,400–1,600 mallocs each (archived 2,799 → 1,394, lzfse 2,823 → 1,422, none 2,537 → 963),
  instructions 404 → 402 G, 537 → 535 G, 291 → 292 G. The final binary on Xcode's `.aea`: 945.5 G, the same 620,272
  calls, the same tree.
- `DiskError.source` carries the source's error, and `AEAError(DiskError)` passes an `AEAError` through as it is.
- Disk's `ExtractionOptions` is `ExtractionSettings` now (`AEAExtractionOptions.scheduling`).

**Same trees.** Both Xcode archives through `nunarchiver`, before and after, every item compared (type, mode, flags,
owner, size, hard-link group, link target, SHA-256 of the contents, and SHA-256 of every extended attribute read raw,
`com.apple.decmpfs` and `com.apple.ResourceFork` included): the `.xip`'s 167,192 items identical, file modification
times included; the `.aea`'s 167,541 identical but for modification times (the archive has none: each run's own).
125,887 of the `.aea`'s files are `UF_COMPRESSED`, in both.

`swift test`: 55 pass; `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: 55 pass.

## 2026-11-20: writing through Disk (baselines `mig-before` → `mig-after`)

NativeAEA's disk writing moved onto **Disk** (`../Disk`, extracted from NativeAEA and NativeZipArchive): the planner,
write queue, writers, file-system limit, APFS compression, metadata, large files in pieces, and the passes after the
writers are Disk's now. NativeAEA keeps decoding and walking, and plans: `ExtractionSink` turns walked entries into
`Planner` calls, and `SegmentContents` (a `PieceSource`) hands Disk's writers ranges of the decoded segment buffers by
reference. ARCHITECTURE.md §7–§8 describe it.

**Every time below was taken under load** (other agents building and benchmarking: load average 15–28 during the
timed rounds, 7–10 for the first "before" runs), so instruction and call counts are the firm numbers; times are
interleaved rounds.

### What moved, what went

- Deleted (Disk owns them): `Writer.swift` (524 lines), `DiskCompression.swift` (266: `Decmpfs`, `ChunkEncoders`,
  `ForkUnpacker`, `EntryTimes`), `Directories.swift` (140: `DirectoryTable`, the descriptor limit), `Metadata.swift` (175:
  xattrs, ACLs, quarantine), and from `Extraction.swift` the context, write jobs, bridges, large files, early links,
  cancellation target, path checks, and the passes after the walk (1,426 → 620 lines, with the new sink and source);
  from `Buffers.swift` the limiter, index pool, latch, first-failure box, timings, and the job queue's watchers (681 →
  468); the ACL and `decmpfs` records. The library went from 7,392 to 5,253 lines.
- Options: `AEAExtractionOptions` keeps `read`, `writerThreads`, `fileSystemWidth` (defaults now Disk's:
  `DiskDefaults`, 24 and 6 here, as before), `diskCompression`, `overwrite`, `restoreOwnership`, `relativeToParents`,
  `copyQuarantine`; adds `progress` (Disk's `ExtractionProgress`) and `collectsTimings` (writer timings, off by
  default: they cost a clock read per step); drops `spreadDirectories` and `hardLinkThreads` (both measured slower).
  `AEAStatistics.hardLinksAfterWriters` went with the link tasks. `nunarchiver` lost `--hard-link-threads` and
  `--spread-directories` and gained `--progress`.
- `DiskCompressionMode` maps to Disk's `StoragePolicy`: `.archived` → `forArchivedType` (`AFT` 13/14 → `.appleArchive`,
  7/8 → `.lzvnForks`: the xip walker asks for LZVN only over 16 KiB, so that's `.xipExpand`), `.lzfse` →
  `.appleArchiveLZFSE`, `.none` → plain. One change of behavior: an archive asking for zlib (`AFT` 3/4, none seen) now
  gets Disk's `.zlibInline` instead of plain.
- Destination: `permissions: .exact` and `keepsSpecialBits` (the archived mode, as `aa` and `xip` restore it),
  devices allowed (made as root, skipped and counted otherwise, as before), quarantine copied with
  `quarantinesDestination` for `.aar` only, `O_RESOLVE_BENEATH` on (Disk's default).

### Correctness

- **Xcode, every item compared** (a manifest of every item: type, mode, flags, owner, size, times, hard-link group, link
  target, SHA-256 of the contents read through the kernel, and SHA-256 of each extended attribute read raw, so the
  stored `com.apple.decmpfs` and `com.apple.ResourceFork` bytes too): the `.xip` (Xcode 27.2 RC), all **167,193** items
  identical to the pre-migration output (directories' and links' times are the extraction's, as `xip --expand` leaves
  them, and weren't compared); the `.aea` (Xcode 27.3 beta 2, `--no-quarantine`), all **167,542** identical but for
  modification times, which Xcode's `.aea` doesn't archive (both outputs have their extraction's time).
- `swift test`: 55 tests pass (57 before: the two `DirectoryTable` tests, `chunkEncodersMadeOnFirstUse` and
  `writeJobsAreSmall` went with their code; `contentsAreSmall` and `reportsProgress` are new, and the xip test checks
  progress too): about 14 s in debug. `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: all 55 pass, the
  bulk suite's two cases (LZBITMAP forks in 1 KiB and 1 MiB segments) included, in 2 s. Among them, the comparisons
  with Apple's tools: `compressesFilesAsAppleDoes` and `restoresMetadataAsAppleDoes` against `aa extract`,
  `extractsAsXipExpandDoes` against `xip --expand`'s rules, and `CancellationTests` (every buffer back after a cancelled
  or failed extraction, in every layout).
- `MetadataTests.restoresMetadataAsAppleDoes` (against `aa extract`: xattrs across segments, ACLs, hard links, the
  quarantine) passes after the move, and also passed on the pre-migration tree today (5 of 5 runs each, filtered and in
  the full suite, macOS 27.2.1 26B131): the failure reported earlier didn't reproduce here, before or after.

### System calls (an interposer counting every file-system call, both builds alike)

| Xcode | Before | After | Change |
|---|---|---|---|
| `.xip`: all calls | 567,486 | 540,947 | **−26,539** |
| … `fchflags` / `fchmod` / `fsetattrlist` | 18,058 / 8,706 / 99,965 | 0 / 0 / 100,186 | |
| `.aea`: all calls | 650,897 | 637,936 | **−12,961** |
| … `fchflags` / `fchmod` / `fsetattrlist` | 125,887 / 12,968 / 0 | 0 / 0 / 125,890 | |

Disk sets a file's flags, mode, and times in one `fsetattrlist`. On the xip, whose files carry times, every compressed
file lost its `fchflags` (**one call fewer per compressed file**: 18,058), and every file whose mode needed an `fchmod`
lost that too. Xcode's `.aea` has no times, so the old writer made one call for the flags (`fchflags`) and Disk makes
one (`fsetattrlist`): there the saving is the 12,968 `fchmod`s only.

### Xcode, timed (interleaved, `/usr/bin/time -l`, loaded machine)

| Run | Before | After |
|---|---|---|
| `.xip` wall (3 rounds) | 11.83, 12.64, 10.77 s | 11.37, 11.82, 11.20 s |
| `.xip` instructions | 1,326.7, 1,334.1, 1,333.3 G | 1,333.1, 1,333.1, 1,324.7 G |
| `.aea` wall (6 rounds) | 9.13, 8.91, 9.71, 9.45, 9.20, 9.83 s | 9.62, 9.41, (56.9), 10.09, 8.68, 9.41 s |
| `.aea` instructions | 949.0, 948.7, 951.5, 951.1, 949.2, 949.3 G | 961.2, 960.8, 955.9, 960.4, 958.9, 960.6 G |
| `.aea` user / system (median) | 84.0 / 38.1 s | 84.0 / 38.2 s |

- **xip:** no change (the medians: 11.83 before, 11.37 after; instructions within their run-to-run spread). The first
  runs, under lighter load: 10.69 s before (the "about 9.9 s" of an idle machine).
- **.aea:** the same time (medians 9.33 and 9.41 s; the first runs, under lighter load, 8.11 s before), and **+1.1%
  instructions** in every round, **found: `fsetattrlist` with only `ATTR_CMN_FLAGS` costs the kernel 62,000
  instructions more than `fchflags`** (a C probe below: 809 K against 747 K per inline-compressed file, 2–5 µs more),
  and Xcode's `.aea` makes that call for 125,887 compressed files with no times: ~7.8 G of the +10 G. With times (the
  xip), the one call is cheaper than the two it replaces (809 K against 833 K), which is why the xip shows nothing.
  `O_RESOLVE_BENEATH` was ruled out (a build without it: 958–962 G, the same). The 56.9 s run coincided with a release
  build of mine on every core; it didn't recur in the next three rounds.

The probe (`flagsprobe.c` in the session's scratch; 5,000 files of a 100-byte inline `decmpfs` type 13 each, one
thread, 4 interleaved rounds, the process's instructions from `proc_pid_rusage`, kernel included):

| Per file after `open` + `fsetxattr(decmpfs)` | Instructions | ns |
|---|---|---|
| `fchflags(UF_COMPRESSED)` (before, no times) | 747,000 | 50,000–52,000 |
| `fsetattrlist(FLAGS)` (Disk, no times) | 809,000 (+62,000) | 54,000–56,000 |
| `fchflags` + `fsetattrlist(MODTIME)` (before, xip) | 833,000 | 58,000 |
| `fsetattrlist(MODTIME \| FLAGS)` (Disk, xip) | 809,000 (−24,000) | 54,000–58,000 |

### Package benchmarks (`mig-before` → `mig-after`, synthetic archive)

The extraction benchmarks now record instructions too (the process's, every thread and the kernel's work for its
calls). `mig-before` ran at a load of about 6 and `mig-after` at about 20, so their times aren't comparable; two
interleaved rounds against the pre-migration tree (a copy of HEAD's NativeAEA, built separately: `ab-old-N` /
`ab-new-N`) are:

| Benchmark | Instructions (old → new, both rounds) | CPU | Wall, round 2 (round 1 overlapped another run) | Mallocs |
|---|---|---|---|---|
| Extract: archived | 401 → 407 G, 400 → 406 G (+1.5%) | 43 → 44 s | 2,129 → 2,179 ms | 1,705 → 2,799 |
| Extract: archived: progress (new) | 406 G, 406 G | 44–46 s | 2,164 ms | 2,799 |
| Extract: lzfse | 534 → 539 G (+0.9%) | 52 → 52 s | 2,481 → 2,439 ms | 1,728 → 2,823 |
| Extract: none | 291 → 293 G (+0.7%) | 32 → 32 s | 1,461 → 1,563 ms | 1,660 → 2,537 |

(`mig-before` → `mig-after`: 399 → 409 G, 532 → 537 G, 290 → 291 G; the "Resolve parents" and "Directory table"
benchmarks went with the directory table.)

- **The same extractions through `nunarchiver`, 4 interleaved rounds each** (no benchmark harness): plain, 282.9–283.0 G
  before and 282.6–283.3 G after, 1.41–1.51 s and 1.44–1.47 s; compressed (`archived`), 390.1–390.8 G and
  392.7–392.9 G (+0.6%: the 28,379 compressed files' `fsetattrlist(FLAGS)`, 1.8 G, above), 2.00–2.25 s and 1.99–2.18 s.
  The calls are identical but for `fchflags` → `fsetattrlist` (an interposer: 90,598 and 132,510 before, 90,602 and
  132,514 after; the 4 more are `mkdirat`s of the destination's own parents). So the extraction itself costs the same,
  and the plain row's +2 G in the benchmark is the harness's (the malloc interposer runs there), not reproduced
  outside it.
- **Mallocs: +1,100 per extraction, fixed**: Disk's setup (writer scratch, the job and path rings, the large-file
  slots: Disk/RESULTS.md measures ~1,040 with 24 writers), not per entry.
- **Progress costs nothing measurable**: 406 G and 406 G with an `ExtractionProgress`, 407 G and 406 G without, in the
  same runs (one relaxed add per file, in a slot per writer).

### Progress

`AEAExtractionOptions.progress` takes Disk's `ExtractionProgress` (relaxed per-writer counters, polled; no Foundation
`Progress`). The extraction sets the bytes it expects from a cheap estimate when it starts (the `.aea` payload's raw
size, the `.aar` file's size, the xip's cpio size from its `Metadata`) and the exact entries and bytes once the walk
has read the stream. `nunarchiver --progress` draws it.

### Disk proposals (Disk was read-only for this work)

1. **`LargeFileToken`'s entry and compression, public** (`public var entry: EntryToken { token }`, `public var
   isCompressed: Bool { compressed }`). A large file needs its `EntryToken` for its blobs (`addExtendedAttributes`) and
   to be a hard-link target, and the planner returns it only inside the token. The workaround reads both with `Mirror`
   once per large file (`ExtractionSink.reflect`): at most one per segment (624 for Xcode's `.aea`), about a
   microsecond and a few allocations each, invisible in the totals above; it traps if the fields are renamed.
2. **Count bridged pieces' bytes in the progress.** A compressed large file's piece in which no 64 KiB chunk ends gets
   no job (`Planner.piece` bridges it into the next one), and the writer counts only `job.count`, so those bytes are
   never counted: with 16 KiB segments (`aea`'s smallest), three quarters of every compressed large file. Fix: count
   them when bridged (`progress?.add(entries: 0, bytes: count)` in that branch of `Planner.piece`), or carry them in
   the completing job. Workaround: `ExtractionProgress` has no public add, so the sink leaves those bytes out of the
   exact total too (`uncountedBytes`): the fraction still reaches 1, and with segments of 64 KiB or more (Xcode's:
   16 MiB) at most a piece per file is left out.
3. **`fchflags` when flags are all there is to set.** `AttributeList.apply` with only `ATTR_CMN_FLAGS` (a compressed
   file with no times, mode change, or owner) costs 62,000 kernel instructions more than `fchflags`: 0.8% of an Xcode
   `.aea` extraction's instructions (7.8 G), no measurable time. With anything else in the list, keep the one call.

## 2026-11-19: M1 Max against M3 Ultra (baselines `aea-2` → `m1max`, synthetic archive only)

> Read against the later sections: both baselines measured the pipeline on its own threads (commit 918278e), before the
> structured-concurrency rewrite and the memory pass below, and with the benchmark settings of that time. The benchmark
> file has since been reworked for runtime (2026-11-19): `Parse 170 headers: synthetic segment 0` is now `Parse
> headers: synthetic segment 0` (same work), and the extraction benchmarks extract each sample into its own directory
> with removal moved to teardown, so their times aren't comparable with `m1max` without a new run on that machine.

Every package's benchmarks were re-run on a new machine. Same macOS (27.2 / 27.2.1) and compiler (Swift 6.4.4,
Xcode 27.3); the hardware differs:

| | M3 Ultra (`aea-2`, 2026-11-18) | M1 Max (`m1max`) |
|---|---|---|
| Cores | 24 P + 8 E (`activeProcessorCount` 32) | 8 P + 2 E (10) |
| P-core clock | ~4.05 GHz | ~3.23 GHz (1.25x lower) |
| Memory | 256 GB, 819 GB/s | 64 GB, 400 GB/s |
| P-cluster L2 | not measured | 12 MB |

Method: one full run, `swift package --disable-sandbox benchmark baseline update m1max --no-progress`, nothing else
benchmarking, fixture `TestData/nativeaea-synthetic` (3.15 GB, 30,363 entries). `corespotlightd` used about one core
during the Bytes runs on this machine (it was indexing new files and couldn't be stopped), so treat the threaded rows
with extra care. Extractions go to `NSTemporaryDirectory()/NativeAEABenchmarks.noindex` on each machine's internal SSD
(different SSDs, not measured separately). The baseline has no Xcode rows (evidently run **without `NATIVEAEA_ARCHIVE`**), so the Xcode rows
(the table in 2026-11-18) have no M1 Max counterpart; only the 8 synthetic-archive timed benchmarks pair. The List and
Extract rows are the median of at most 5 and 3 iterations. Ratios are M1 Max time over M3 Ultra time (above 1 =
slower; the clock alone is 1.25).

### Thread counts

The benchmarks use `AEAReadOptions` and `AEAExtractionOptions` defaults (fact from the sources):

| Setting | Default | M3 Ultra | M1 Max |
|---|---|---|---|
| `decodeThreads` | `activeProcessorCount` | 32 | 10 |
| `extraBuffers` | 8 | 8 | 8 |
| `writerThreads` | 24 | 24 | 24 |
| `fileSystemWidth` (writers in file system calls) | 6 | 6 | 6 |

So decoding scales with the machine, but writers (24, including compression with `archived`) and file system width (6)
do not: on the M1 Max, 10 decoders and 24 writers share 10 logical CPUs. Nothing was tuned for the M1 Max.

### Headline

Geometric mean of the time ratio over the 8 paired benchmarks: **1.93**. It is two groups:

| Kind | n | Geomean | Rows |
|---|---|---|---|
| Single-threaded (decode one segment, open and verify, parse headers) | 4 | **1.20** | 1.36, 1.24, 1.13, 1.08 |
| Threaded (list, extract) | 4 | **3.10** | 3.01, 2.70, 3.28, 3.47 |

Same-code check: instruction counts exist only for the single-threaded rows (the threaded benchmarks record time,
CPU, and memory, not instructions or mallocs: the malloc interposer traps on thread exit). Both decode rows are
identical (1,132 M and 929 M), parse headers is identical (63 K), open and verify is −2.7% (3.29 M → 3.20 M), under 3%;
mallocs are identical (0, 0, 287). The M3 baseline was taken at a slightly earlier commit than HEAD, and for the
threaded rows no counter confirms the code is the same.

### Benchmarks

| Benchmark | M3 Ultra | M1 Max | Ratio | Instructions |
|---|---|---|---|---|
| Decode segment 0, Bytes decoder | 90 ms | 122 ms | 1.36 | 1,132 M, identical |
| Decode segment 0, Compression's decoder | 107 ms | 133 ms | 1.24 | 929 M, identical |
| Parse 170 headers (segment 0) | 3.50 µs | 3.79 µs | 1.08 | 63 K, identical |
| Open and verify | 218 µs | 246 µs | 1.13 | 3.29 M → 3.20 M (−2.7%) |
| List (decode, verify, parse), Bytes | 1.211 s | 3.645 s | 3.01 | not recorded |
| List, Compression | 1.460 s | 3.947 s | 2.70 | not recorded |
| Extract, `archived` (APFS-compressed) | 1.860 s | 6.094 s | 3.28 | not recorded |
| Extract, `none` | 1.261 s | 4.370 s | 3.47 | not recorded |

### Observations

Measured:

- **One thread: 1.08–1.36, geomean 1.20**, a little under the 1.30–1.34 geomeans of the Bytes, MQTT, and NativeZip
  suites. Two of the four are µs-scale rows (parse 3.5 µs, open and verify 218 µs), where a few hundred ns of
  timer or cache effect is ±8%. The segment decodes are the substantial ones: the Bytes
  decoder (the Swift LZMA2) is 1.36, Compression's 1.24, with identical instructions on both machines, so the Swift
  decoder loses more than the clock (1.25) going to the M1 Max and Compression's loses about the clock. Not
  investigated (the LZMA decoder is branch- and latency-bound; a different core's branch prediction and load-to-use
  latency could account for it).
- **Threaded rows 2.70–3.47**, geomean 3.10: about 2.6x the single-thread geomean. The P-core ratio is 3.0
  (24 against 8) and the P-core cycles ratio 3.76 (24 × 4.05 against 8 × 3.23 GHz). One-thread ratios of 1.2–1.36 times
  3.0 would be 3.6–4.1; list measures 2.7–3.0 and extract 3.3–3.5. Interpretation: perfect scaling on both machines
  would put the ratio near 3.6–4.1; list stays well below it (the M3 Ultra's 32 threads don't all pay off, or the
  M1 Max's 10 do better than that), and extract comes closer. The E cores and the read side (memory, one archive
  mapping) are not accounted for.
- **Extraction is the worse ratio**: archived 3.28 and none 3.47, against list 3.01 and 2.70. Extract minus list
  (difference of medians of separate benchmarks, Bytes decoder):

  | | M3 Ultra | M1 Max | Ratio |
  |---|---|---|---|
  | `none` minus list | 0.050 s | 0.725 s | 14x |
  | `archived` minus list | 0.649 s | 2.449 s | 3.8x |
  | `archived` minus `none` (compression) | 0.599 s | 1.724 s | 2.9x |

  Writing the files adds 4% to decoding alone on the M3 Ultra (1.261 against 1.211 s) and 20% on the M1 Max (4.370
  against 3.645 s). The compression of disk blocks (`archived` minus `none`) costs 2.9x as much on the M1 Max, about
  the P-core ratio, as CPU-bound work spread over the writers would. The 0.725 s `none` figure is what an extraction
  needs beyond decoding on the M1 Max.

  Interpretation, not measured: on the M3 Ultra the writers and six file system slots hide behind the decoders on
  idle cores; on the M1 Max, 10 decoders and 24 writers on 10 logical CPUs compete, and the walker thread with them.
  Per-thread running time (`Tools/tasks`) would say; it wasn't run. Whether `fileSystemWidth` 6 suits this SSD is open
  too: AGENTS.md has APFS peaking near 4 threads on the M3 Ultra, and it was not swept on the M1 Max.
- **Entries a second** (30,363 entries over the extract time, rough, directories included): `none` 24 K on the M3
  Ultra, 6.9 K on the M1 Max; `archived` 16 K and 5.0 K. Both are below the 46,000 small files a second AGENTS.md
  measured for APFS creation on the M3 Ultra, consistent with decoding 3.15 GB of LZMA2 being the larger cost on this
  archive on both machines (not separated here).

Not done: the Xcode archive (`NATIVEAEA_ARCHIVE=…`) on the M1 Max; CPU-total and peak-memory columns for the threaded
rows (they are in the baselines, but the comparison tool was run for time, instructions and mallocs only);
`decodeThreads`, `writerThreads` and `fileSystemWidth` sweeps for 10 cores; `Tools/tasks` and `Tools/counters` runs.

The command-line tool `unaea` is now `nunarchiver` (it also expands `.xip` files); entries before 2026-11-19 (xip) keep
the old name.

## 2026-11-19 (concurrency): structured Swift concurrency, and 190–270 MB less memory

The pipeline's threads, `NSCondition`s, `DispatchGroup`s, `DispatchSemaphore`s, `concurrentPerform` loops, and
`Task.detached` are gone: each operation is one task tree (the walker in the calling task; decoders, the block
producer, writers, link tasks, and the xip content check as child tasks) with one cancellation handler. `extract`,
`forEachEntry`, `decrypt`, and the new `verify` are `@concurrent async throws(AEAError)`; cancelling the caller
throws `AEAError.cancelled` with every pool buffer released. The waits (a free buffer, a job, room in the queue, a
file system permit, a large-file slot, a fork's turn, a decoded chunk) are `Mutex` state plus a continuation, taken
synchronously when nothing has to wait. ARCHITECTURE.md describes it.

Old (threads) against new, interleaved on an idle machine, 3 rounds, medians (`/usr/bin/time -l`):

| | Wall (s) | User (s) | Sys (s) | Instructions (G) | Peak footprint (MB) |
|---|---|---|---|---|---|
| xip, verify | 2.11 → 2.11 | 46.4 → 46.5 | 0.7 → 0.7 | 428.5 → 427.7 | 950 → 815 |
| xip, extract | 10.30 → 10.01 | 109.9 → 110.4 | 37.7 → 36.1 | 1373.6 → 1373.7 | 1449 → 1213 |
| aea, verify | 2.67 → 2.74 | 55.9 → 55.8 | 0.6 → 0.6 | 484.8 → 484.8 | 1095 → 1077 |
| aea, extract | 9.39 → 9.64 | 82.8 → 82.8 | 45.0 → 43.9 | 1021.1 → 1023.2 | 1627 → 1359 |

(xip: Xcode 27.2 RC; aea: Xcode 27.3 beta 2.) The aea extraction's wall time was 0.08–0.25 s higher in each round
with CPU time equal or lower; the xip's 0.2–0.5 s lower. The xip extracted by both: 126,027 files with identical
contents (MD5 of each), 11,204 links with identical targets, and the same mode, size, flags, and times; the block
counts `stat` reports differ on a few hundred files between any two runs, old against old too.

What mattered:

- **`nonisolated(nonsending)` on every internal async function.** Without it the walker made about 4
  `swift_task_switch` checks per entry (1,001-file archive: 21,374 for an extraction, 1,481 with it, about one per
  real suspension: a writer waiting for one of the 6 file system permits).
- **`UnsafeContinuation` in release builds** (checked in debug): a checked continuation allocates per wait, and a
  writer waits about once per file.
- **32 CPU-bound decoder tasks didn't starve the walker.** Yielding after each segment, or decoders at a lower
  priority than the walker, measured no different (xip extraction 10.1–11.1 s across all variants): no task
  executor on Dispatch was needed. The CLI runs its work in a child task at `.userInitiated` (the async main task is
  at 21, the old threads were user-initiated).
- **Decoding segment 0 inline to look for `pbz` cost 0.15 s on every `.aea`** (the other 31 decoders idle
  meanwhile): the decoders start at once, and the consumer's `prepare()` looks at segment 0 when it's published.

Memory and allocations (peak footprint in the table above):

- **Read buffers give their pages back**: each decoder's 16 MiB read buffer stayed resident up to the largest
  stored segment it had seen. `madvise(MADV_FREE_REUSABLE)` past a 2 MiB floor after each segment: xip extraction
  1398 → 1228 MB, aea 1597 → 1363 MB, system time unchanged (floors of 0 and 1 MiB saved 15–35 MB more for +0.1 s of
  system time in listings; 4 and 8 MiB saved less).
- **Stored AEA segments are read straight into the pool buffer**, MACed and decrypted there. With an `.aea` holding
  a `pbz` stream, the upstream pool starts at `decoders + extra + 2` buffers (writers never hold them) and grows
  only if the stream turns out plain: a 1.1 GB pbz-in-AEA archive of stored segments, extraction 2892 → 2003 MB.
- **Encoders and decoders made on first use** (a writer's three `decmpfs` encoders were 1.9 MB zeroed, a decoder's
  inflate window 160 KiB whatever the archive's codec): about −35 MB.
- **Opening**: HKDF's extract and HMAC key setup once for all segment keys, tables reserved once: 2.31 M → 1.92 M
  instructions, 63 → 30 mallocs (189 segments). Header parsing with `do throws(BytesError)`: 66 K → 63 K
  instructions per 170 headers, no `swift_allocError`.
- **Per-entry allocations**: verifying without `-l` built 1–2 strings per entry (176,000 mallocs → 3,000 with
  `verify`); a `[UInt8]` path per directory (aea extraction 34,781 mallocs → 4,712, in the walker's arena now).
- Smaller: the early-link queue only when it's used (8.7 MB), `WriteJob` 456 → 312 bytes (the ring 7.5 → 5.1 MB),
  small buffers without 16 KiB alignment, the directory table only with `relativeToParents`.

Not done: `Paths.check` and `Cpio.octal` vectorized (91 and 32 ns per entry, 20 ms of a 10 s extraction together).
Not measured: `--hard-link-threads` at Xcode's scale (tests only; its retry for a file not yet created still
sleeps 200 µs, with `Task.sleep`), decrypting the real `.aea` to a file, `--fetch-key`.

## 2026-11-19 (xip): Xcode's `.xip`, expanded as `xip --expand` expands it, 4.8x faster

`nunarchiver` reads Xcode's `.xip` downloads (format: FORMAT.md §4; the implementation and the comparison with Apple's
tool and unxip: [XIP-REPORT.md](XIP-REPORT.md)). Input: `Xcode_27.2_Release_Candidate.xip` (2.05 GB; 10.35 GB of cpio
in 617 xz blocks of 16 MiB; 167,193 items, 126,027 files, 32,009 hard-linked names), checked on 27.1 RC and 27.3 beta.

**Output identical to Apple's.** Every item of 27.2 compared with `xip --expand`'s: metadata of every file (mode,
flags, size, modification time), extended attribute names, contents, the storage decisions (27,035 files in LZVN forks,
98,992 plain), and the stored `decmpfs` bytes of every fork. Only directories' and links' times differ (both tools
leave them at the time of extraction). Two rules had to be found from the data:
- **Which files:** over 16 KiB, not PNGs, and the fork saves a fifth of the 4 KiB blocks (FORMAT.md §4).
- **The room:** `xip` gives each LZVN chunk only its own size. With 64 KiB of room (as for `aa`'s LZBITMAP), 42 files'
  short last chunks (20–1,564 bytes) compressed where Apple's are raw: LZVN needs 1–10 bytes beyond its stream. With the
  chunk's own size, all 154,171 chunks match (153,662 compressed, 509 raw). Before Bytes' LZVN encoder took
  Compression's parse, 26,171 forks differed.

### Timing (idle machine, `bench-xip.sh` in the session's scratch, interleaved rounds, warm cache)

Xcode 27.2, three rounds (min / median / max):

| Run | Wall | User | System | Peak memory |
|---|---|---|---|---|
| `xip --expand` (Apple) | 47.34 / 47.79 / 48.40 s | 148 s | 38 s | 1.44 GB |
| `unxip` (LZFSE forks) | 21.31 / 21.59 / 21.89 s | 126 s | 73 s | 5.05 GB |
| `unxip -c` (plain files) | 18.41 / 18.67 / 18.85 s | 58 s | 67 s | 4.02 GB |
| `nunarchiver -d` (as Apple: LZVN) | **9.91 / 9.92 / 10.05 s** | 111 s | 36 s | 1.45 GB |
| `--hard-link-threads 4` | 10.92 / 11.10 / 11.23 s | 110 s | 48 s | 1.46 GB |
| `--disk-compression lzfse` (unxip's codec) | 9.20 / 9.31 / 9.44 s | 91 s | 37 s | 1.46 GB |
| `--disk-compression none` | 7.87 / 8.03 / 8.03 s | 46 s | 34 s | 1.43 GB |
| verify + list (no `-d`) | 2.07 / 2.08 / 2.11 s | 46 s | 0.7 s | 0.95 GB |

27.1 RC and 27.3 beta, two rounds each: Apple 47.3 / 47.3 and 47.5 / 47.6 s; unxip 21.5 / 21.3 and 21.3 / 21.6 s;
`nunarchiver -d` 9.85 / 10.11 and 9.97 / 10.05 s; verify + list 2.13 / 2.16 and 2.17 / 2.13 s.

- **Against Apple: 4.8x** (9.9 against 47.8 s), with the same output, and verifying what `xip` doesn't check (the RSA
  signature and its chain to Apple Root CA, the TOC, `Content`'s and `Metadata`'s SHA-1s).
- **Against unxip: 2.2x** as Apple stores the files, **2.3x** with unxip's own LZFSE (9.31 against 21.59 s) and 2.3x
  plain (8.03 against 18.67 s), in less than a third of its memory (1.45 against 5.05 GB) and half its system time.
  unxip checks nothing, leaves every file at the extraction time, and compresses every file over 4 KiB whose LZFSE
  is smaller (50,073 files, 3.38 GiB on disk, against Apple's 27,035 in 3.67 GiB; `--disk-compression lzfse` keeps
  Apple's choice of files: 3.48 GiB).
- **Bytes' xz decoder against Compression's** (`--decoder system`), verify + list, three rounds: 2.09–2.14 s
  against 2.48–2.53 s (−16% wall, 46.7 against 55.6 s of user time).
- **Where the time goes** (`-v`, 9.87 s): the walk takes 6.58 s, 5.36 s of it waiting for decoded blocks, which the
  writers hold until their files are written; then the 26,062 later hard-link names, 2.59 s on 6 threads
  (about 280 µs of kernel time each); then the last writers (0.42 s) and symbolic links (0.28 s). The writers'
  summed time: 33.8 s waiting for admission to the file system, 9.2 s in `open`, 14.9 s compressing (outside the
  admission limit), 3.9 s writing data, 3.3 s forks, 3.1 s times and flags, 1.6 s `close`.
- **The AEA defaults are the xip's best too** (two rounds each): file-system width 4: 11.2 s, **6: 9.8–10.1 s**, 8:
  10.45 s, 12: 11.2–11.4 s; extra decoded blocks 8 (default), 32, or 64: the same (9.8–10.0 s).
- **Hard links during the writes** (`--hard-link-threads 4`): 11% slower with 30% more system time; links are made
  after the writers by default.

## 2026-11-19: APFS compression with BytesCompression's LZBITMAP encoder, byte for byte as `aa extract`

Disk compression (`decmpfs` types 13 and 14) now uses `LZBitmapEncoder`, whose output and failures are Compression's
exactly (Bytes' RESULTS-lzbitmap.md); LZFSE (types 11 and 12, which Xcode doesn't use) uses `LZFSEEncoder`, the open
lzfse reference's streams, which differ from Compression's in a few block boundaries (so such files decode the same but
may not be stored byte for byte as `aa` stores them; a test checks form and contents against `aa`). Checked
on Xcode by extracting it with `unaea` and `aa extract` and comparing every item: metadata, extended attribute names,
contents, storage form, and now also each file's stored `com.apple.decmpfs` attribute and resource fork bytes.

That comparison found a difference the earlier one (storage form only) couldn't: Compression's LZBITMAP output depends
on the destination capacity it's given, not just whether it fits. Its compressed path needs working room beyond its
result, so with little room it fails or stores, and with less room than 64 KiB, some full chunks came out larger
(64,688 bytes against 64,561). `unaea` gave each chunk exactly its own size, as the old Compression-based code did:
- **1,604 files differed** in stored bytes (same forms and contents). Of these, 1,554 were small inline files stored
  raw (0xFF) that `aa` compresses: a 321-byte plist needs 337 bytes of room to compress to 277. The other 50 were the
  short last chunks of fork files.
- **`aa`'s rule, found from the data:** every chunk gets 64 KiB of room, whatever its size. Tried first: the encoder's
  own `maximumCompressedSize` (+47 bytes: 26 differed); a whole chunk past each chunk (37 differed: too much room
  compresses full chunks `aa` stores); the inline attribute's 3,584 bytes for one-chunk files (every one of the
  115,930 matched, as does 64 KiB, so the simpler rule won).
- **Now every one of Xcode's 167,542 items matches `aa extract` byte for byte**, compressed bytes included.

### The timing pass (idle machine, three interleaved rounds, `bench-xcode2.sh` in the session's scratch)

| Run (Xcode 27.3 beta 2) | Wall (min / median / max) | User | System | Peak memory |
|---|---|---|---|---|
| `unaea -d` (quarantine copied, as `aa`) | 8.82 / 8.93 / 10.40 s | 83 s | 41 s | 1.69 GB |
| `--no-quarantine` | 7.70 / 7.93 / 8.32 s | 83 s | 35 s | 1.66 GB |
| `--no-quarantine`, Compression's LZBITMAP encoder (an A build) | 7.75 / 8.05 / 8.33 s | 86 s | 36 s | 1.69 GB |
| `--no-quarantine --scheduler tasks` | 7.74 / 7.93 / 8.25 s | 83 s | 36 s | 1.67 GB |
| `--disk-compression none` (plain files) | 5.34 / 5.35 / 5.36 s | 55 s | 24 s | 1.63 GB |
| verify + list (`unaea`, no `-d`) | 2.66 / 2.67 / 2.74 s | 56 s | 0.6 s | 1.14 GB |
| verify + list, `--scheduler tasks` | 2.67 / 2.68 / 2.68 s | 56 s | 0.6 s | 1.15 GB |
| `aea decrypt -o /dev/null` (Apple) | 3.60 / 3.62 / 3.64 s | 64 s | 0.5 s | 1.09 GB |
| `aa extract` (Apple, once) | 46.7 s | 136 s | 340 s | 1.32 GB |

- **Bytes' LZBITMAP encoder against Compression's:** the writers' summed compression time fell from 10.5–11.0 s to
  9.4–10.1 s (−8%), and user time by 3.3 s; wall time is the same within noise, because extraction is bound by the
  file system (writers' summed time: 94 s waiting for admission to it, 14 s in `open`, 11 s setting attributes, 6 s
  writing forks, against 10 s compressing).
- **Swift concurrency's pool against threads for the segment decoders:** no difference, in extraction (7.93 s
  against 7.93 s median) or verification (2.68 against 2.67 s). Decoding is 24 independent CPU-bound LZMA jobs
  feeding one walker through a buffer pool: either scheduler keeps every core busy, and the walker's wait for
  segments (2.4 s) is the same. Threads stay the default (no executor hops in the per-segment handoff); tasks
  remain an option for callers already in async code.
- **Against Apple:** extraction 5.2x faster than `aa extract` with its quarantine behavior (5.9x without), with 8x
  less system time; verify + list 1.36x faster than `aea decrypt` alone.
- **Unchanged from the last pass**, within noise: the default (9.09–9.35 s then), no quarantine (7.91–8.01 s), plain
  files (5.4 s), verify + list (2.77 s). The security fixes (links made relative to an opened parent, path-based
  quarantine for directories) cost nothing measurable.

## 2026-11-18 (later): every profile, Apple Archive files, and `aa extract`'s metadata, on Bytes alone

### What changed

- **All six profiles**, checked against archives `aea encrypt` makes for each at test time:
  - 1 and 2: a symmetric key.
  - 3 and 4: ECDH with the recipient's private key.
  - 5: a password, through scrypt.
  - 0, 2 and 4 are signed; on 2 and 4 the signature is encrypted.

  The key schedule is in FORMAT.md. Segments are MACed as stored, then decrypted in the decoding thread's read
  buffer (straight into the output when stored uncompressed) with AES-CTR as CommonCrypto counts: only the IV's last
  8 bytes, which needed a new counter layout in BytesCrypto.
- **IPSW disk images:** the four `.dmg.aea` files of an iPhone18,1 27.0.1 IPSW (profile 1, LZFSE segments) decrypt
  to the same bytes as `aea decrypt`. The key comes three ways:
  - from `--key`;
  - from the auth data's WKMS request, opened with HPKE using a PEM private key (`--fcs-key`);
  - downloaded from the URL in the auth data (`--fetch-key`).
- **`unaea -o FILE`** decrypts to a file, whatever the contents, with `--range-offset` and `--range-size` (only the
  segments a range needs are read).
- **Apple Archive files and `pbz` streams:** `aa archive`'s default output, with blocks of every algorithm (`e x z
  4 b m`), decodes in parallel, on its own (`AppleArchiveFile`) or inside an AEA container. The walker takes any
  chunk source (`ChunkSource`): AEA segments, `pbz` blocks from a file or from upstream segments (copied into
  staging buffers, since blocks cross segments), or slices of a plain file.
- **What `aa extract` restores:**
  - extended attributes, on files, directories and links;
  - ACLs (through `acl_*`, which allocates: only entries with one get there);
  - hard links (the first member is written, the rest linked);
  - FIFOs; devices with root, otherwise skipped and counted;
  - the archive file's quarantine attribute, on every item, and on the destination for a plain `.aar` but not an
    `.aea`, as `aa` does.

  Entries with metadata are finished after the writers: owner-writable until then, then attributes, ACL, mode, times
  and flags.
- **Storage decided on the whole file:** a file across segments always compresses its pieces into the fork. If the
  whole fork doesn't pay, it's read back, decoded with BytesCompression and written plain. Xcode now matches `aa
  extract` file for file (88,006 inline, 37,881 fork, 318 plain), including the `Assets.car` that differed. A
  64 KiB chunk can now span any number of small segments, up to the seven a bridge holds.
- **Only Bytes:** segments and blocks decode with BytesCompression (LZMA, zlib, LZFSE, LZ4, LZBITMAP, LZRAVEN), and
  every check uses BytesCrypto:
  - signatures (P-256);
  - certificate chains (X.509 parsing, P-256 and P-384 ECDSA, validity, CA flags; Apple Root CA - G3 pinned by
    fingerprint, or roots the caller gives);
  - ECDH, HPKE and scrypt.

  The library imports neither CryptoKit nor Security. Compression is left for writing APFS-compressed files (its
  LZBITMAP encoder: no encoders yet) and for `--decoder system`, kept for comparison. (Since 2026-11-19, above, the
  files are written with BytesCompression's encoders too: Compression remains only for `--decoder system`.)

### Results (Xcode, warm cache, interleaved, two rounds, `/usr/bin/time -l`)

| Command | Wall (s) | User (s) | System (s) | Peak footprint |
|---|---|---|---|---|
| `aa extract` (Apple; copies the quarantine) | 46.89 | 136.9 | 344.9 | 1.32 GB |
| `unaea -d` (copies the quarantine, as `aa`) | **9.35, 9.09** | 86.1 | 42.8 | 1.67 GB |
| … `--no-quarantine` | 8.01, 7.91 | 85.9 | 35.3 | 1.66 GB |
| … 16 decoders, 2 spare buffers | 8.75, 8.25 | 85.1 | 35.2 | 1.05 GB |
| … 16 decoders, 16 writers, no spares, mapped | 8.62, 8.38 | 84.1 | 34.0 | **0.60 GB** |
| … `--spread-directories` | 13.44, 12.49 | 84.5 | 23.4 | 1.65 GB |
| … `--disk-compression none` | 5.40, 5.48 | 55.5 | 23.9 | 1.56 GB |
| `aea decrypt -o /dev/null` (Apple) | 3.62, 3.62 | 63.5 | 0.5 | 1.09 GB |
| `unaea` (verify and list) | **2.77, 2.78** | 55.7 | 0.6 | 1.14 GB |
| … with Compression's LZMA decoder | 3.30, 3.28 | 65.5 | 0.6 | 1.14 GB |

- **5.1x `aa extract`** with the same output. Every check against `aa extract` passes:
  - contents: 0 differences in 10.43 GB, read through the kernel;
  - mode, flags, size and link target of all 167,542 items: identical;
  - storage, file for file: identical;
  - extended attributes (the quarantine) on all 167,541 items: identical.
- **The quarantine costs 1.2 s (15%):** one more attribute per item, 167,541 of them. It's on by default because
  `aa` does it.
- **Unchanged otherwise:** without it, 7.9–8.0 s against 7.75–7.92 before this work. The whole-file decision, the
  metadata passes and the chunk-source walker cost nothing measurable.
- **Spreading file system calls across directories was 60% slower:** lanes of one writer each, chosen by the
  parent's path. Xcode's directories are uneven, so most writers waited on a few lanes. Kept as
  `--spread-directories`, off. One directory or many didn't matter in the microbenchmark either.
- **Memory:** 16 decoders and 2 spare buffers use 1.05 GB at +4–9%; the lean set uses 0.60 GB at +5–8%. Defaults
  are unchanged.

IPSW root file system image (`043-68786-664.dmg.aea`: 8.99 GB, 10.38 GB decrypted, LZFSE segments of 1 MiB),
interleaved, second and third runs (the first, cold, took 4.6 s):

| Command | Wall (s) | User (s) | Peak footprint |
|---|---|---|---|
| `aea decrypt -o` (Apple) | 1.63, 1.55 | 14.0 | 76 MB |
| `unaea -o` (Bytes' LZFSE) | 1.57 | 14.0 | 103 MB |
| `unaea -o` (Compression's LZFSE) | 1.73, 1.60 | 14.6 | 103 MB |

The same speed as Apple's: both write 10.4 GB at about 6.7 GB/s, the disk's rate. The outputs are byte-identical.

### Correctness checks

26 tests (`swift test`), several of them parameterized:
- every profile against `aea encrypt`;
- wrong keys;
- ranges;
- `pbz` with every algorithm, inside and outside AEA;
- corrupt blocks fail cleanly: no hang with 8 threads waiting on buffers or staging;
- metadata item by item against `aa extract`, including a 50 KB extended attribute across segments, ACLs, three
  names of one file, and an attribute on a link;
- FIFOs, sockets and devices;
- storage decisions against `aa extract` on files whose start and whole disagree, at 16 KiB, 64 KiB and 1 MiB
  segments;
- Xcode's certificate chain against Security's verdict, and damaged signatures, names and keys rejected.

### Notes

- **`pbz` blocks carry no checksums:** damage to a stored block can't be detected, by `aa` either.
- **`--fetch-key` waited for the first time on macOS's network prompt for Apple's domain:** URLSession hung until
  the user approved it, while curl went through.
- **LZVN segments (`f`) stayed unsupported here:** nothing seemed to make them to check against. (Later the same
  day: libAppleArchive writes them given algorithm 0x900; `f` segments and `pbzf` blocks are supported and tested,
  see FORMAT.md.)

## 2026-11-18: a reader and extractor for Apple Encrypted Archives

(The first version, kept as it was measured. Superseded since by the sections above: signatures and chains with
BytesCrypto instead of CryptoKit and Security, files written with BytesCompression's encoders, storage decided on the
whole file, and every file matching `aa extract`.)

### Results

Interleaved runs (two rounds, each command in turn, under the shared benchmark lock; `/usr/bin/time -l`):

| Command | Wall (s) | User (s) | System (s) | Peak footprint |
|---|---|---|---|---|
| `aa extract -i Xcode.aea -d out -sign-pub key` (Apple) | 47.06, 47.33 | 137.4 | 347.0 | 1.26 GB |
| `unaea Xcode.aea -d out` (APFS-compressed, as Apple's) | **7.92, 7.75** | 84.8 | 35.1 | 1.54 GB |
| … with Compression's LZMA decoder | 8.16, 7.89 | 94.9 | 34.9 | 1.54 GB |
| … lean: 16 decoders, 16 writers, no spare buffers, mapped input | 8.50, 8.36 | 82.4 | 33.8 | **0.57 GB** |
| `unaea Xcode.aea -d out --disk-compression none` | 5.62, 5.46 | 55.6 | 24.1 | 1.51 GB |
| `aea decrypt -i Xcode.aea -o /dev/null -sign-pub key` (Apple; decode and verify only) | 3.62, 3.58 | 63.5 | 0.5 | 1.04 GB |
| `unaea Xcode.aea` (decode, verify, and parse every entry) | **2.81, 2.70** | 55.7 | 0.6 | 1.09 GB |
| … with Compression's decoder | 3.23, 3.32 | 65.4 | 0.6 | 1.08 GB |

- **6.0x Apple's extractor**, with the same result: every file's bytes (10.43 GB, read back through the kernel's
  decompression), every mode, flag, size, and link target equal to `aa extract`'s; the same storage decisions (88,006
  inline, 37,882 resource fork, 317 plain against Apple's 37,881 and 318: the one file differs because it spans
  segments, see below); 4,049,280 KB on disk against Apple's 4,049,568.
- `aa extract` spends 347 s in the kernel (lock contention: it writes from 32 threads); unaea 35 s.
- Verifying the archive (signature, every MAC, every SHA-256) and parsing all of it: 1.3x `aea decrypt`, which
  doesn't parse. Opening and checking the prologue, the certificate chain, and the three cluster headers: 1.2 ms.

Package benchmarks (`aea-2`, p50):

| Benchmark | Bytes decoder | Compression |
|---|---|---|
| Decode Xcode's segment 0 (16 MiB, headers and text: the slowest) | 150 ms, 1,670 M instructions | 186 ms, 1,318 M |
| Decode the synthetic archive's segment 0 | 90 ms | 107 ms |
| List Xcode (decode, verify, parse) | 2.69 s, 56 CPU-s | 3.23 s, 66 CPU-s |
| Extract Xcode, compressed / plain | 8.49 s / 5.69 s | |
| Extract synthetic (3.15 GB, 30,363 entries), compressed / plain | 1.86 s / 1.26 s | |
| Parse Xcode segment 0's 308 headers | 106 K instructions, 5.9 µs (19 ns a header) | |
| Open and verify Xcode's archive | 1.2 ms, 7.9 M instructions, 287 mallocs (synthetic) | |

The segment decoder allocates nothing (0 mallocs per segment, both decoders). The threaded benchmarks don't count
mallocs: package-benchmark's interposer traps when a thread exits (`count_free` → `_tlv_get_addr` → `calloc` in
`_pthread_tsd_cleanup`), so they measure time and memory only.

### The pipeline

1. **Open**: positioned reads of the prologue (4 KB) and each cluster header (18 KB); the signature (CryptoKit's
   P-256), the certificate chain (Security's trust evaluation), and the root and cluster header MACs (BytesCrypto's
   HKDF and HMAC) checked; a table of segments with their checksums, MACs, and keys.
2. **Decode**: a thread per core takes a free buffer from a fixed pool, then the next segment (in that order, so the
   segment the walker waits for always has one), reads it (`pread` into its own buffer, or from a mapping), checks
   its MAC, decodes it (BytesCompression's `LZMA2Decoder`), checks its SHA-256, and publishes it.
3. **Walk**: one thread takes segments in order and parses headers. A header across a segment's end is made
   contiguous by copying its first bytes (at most 64 KiB) into a carry region before the next segment's bytes; file
   contents are never copied. It checks every path (no `..`, empty components, NUL, or absolute paths), creates
   directories, and queues files as jobs pointing into the buffers, each holding a reference to them.
4. **Write**: writer threads compress (LZBITMAP, 64 KiB chunks, Compression's encoder) outside a semaphore, then make
   the file inside it, at most 6 at once: `open`, the resource fork (`fsetxattr` at a position), the `decmpfs`
   attribute, `fchflags`, `close`. A file across segments is written in pieces as they arrive.
5. **Finish**: symbolic links last (so nothing is written through one), then directories' modes, times, and flags.

Nothing is allocated per file or per segment: buffers, read buffers, writer scratch, Compression's scratch, and the
LZMA model are made once. Each file is created with `O_NOFOLLOW_ANY` and `O_EXCL`.

### How it got here (Xcode, compressed output, warm cache)

| Step | Wall (s) |
|---|---|
| First correct extraction: 12 writers doing everything | 11.36 |
| Compression outside a file system semaphore (24 writers, 6–8 inside) | 9.0–9.4 |
| Pieces of large files compressed in parallel, in place; 128 large-file slots | 8.5 |
| BytesCompression's LZMA decoder | 7.75–7.92 |

**The file system is the limit.** Writers spent 33 s in file system calls in total (`open` 11–20 s, the `decmpfs`
attribute 10–18 s, resource forks 6–10 s, `fchflags` 4–6 s; sums across threads, from the extractor's own timers),
against 11 s compressing. More writers in the kernel made everything slower:

| Writers in the file system | 8 | 16 | 24 | 32 |
|---|---|---|---|---|
| Xcode, plain files (s) | 5.78 | 7.28 | 8.34 | 9.45 |
| Xcode, compressed, writers compressing too (s) | 11.2 | 10.5 | 14.0 | 16.8 |

A microbenchmark (create a file, write or set the `decmpfs` attribute and flag, close; 60,000 files) showed APFS
peaking at 4 threads, the same in one directory or one per thread, so the contention is in the file system, not
the directory:

| Threads | 1 | 4 | 8 | 16 |
|---|---|---|---|---|
| Files a second, one directory | 14,282 | 45,998 | 36,690 | 32,571 |
| One directory per thread | 20,381 | 49,818 | 36,466 | 15,407 |
| With the `decmpfs` attribute and flag, one directory | 15,068 | 44,451 | 39,000 | 32,527 |

So compression (about 27 CPU-s of LZBITMAP at 385 MB/s a core) runs on 24 writers and the calls on at most 6.
Paths 12 components deep cost about 20% (35,464 files a second at 4 threads against 42,921).

**Large files waited on each other.** With 4 slots for files across segments, the walker waited 6.0 s of 9.0 s for
one: a file's pieces compressed one after another (each needs the fork offset where the last ended), each holding
its 16 MiB buffer. Now a piece compresses as soon as it arrives, chunk by chunk, moving each chunk's output back
over its own consumed input in the segment buffer (no other job reads those bytes, and a piece's output stays behind
its unread input; if it would catch up, the rest is compressed after its turn); its turn is only the writes. With
128 slots the wait is gone (8.5 s from 9.0).

**Decoding**: BytesCompression's new `LZMA2Decoder` (Bytes' RESULTS.md, 2026-11-18) is 1.14–1.24x Compression's
per core on Xcode's segments. Decoding all 624 segments takes 56 CPU-s instead of 66, and the verified listing 2.7 s
instead of 3.3. Extraction gains less (file system bound), but the CPU freed helps the compressors and the kernel.

**Memory**: 1.54 GB by default, mostly the pool (decoders + writers + 8 spares, 16 MiB each). Decoding 2.5x faster
than the file system can write needs only about 16 decoders: 16 decoders, 16 writers, no spares, and a mapping
instead of read buffers is 571 MB at +7% time. (Mapped input showed 3.0 GB of resident memory, file pages the kernel
can drop, but a 970 MB footprint against 1.42 GB with positioned reads.)

### Matching Apple's output

- Apple's `aa extract` writes files as `decmpfs` type 13 when the attribute is at most 3,584 bytes, type 14
  otherwise, and plain when the fork would be at least 93% of the raw size. Files within one segment decide on the
  whole file (when a fork doesn't pay, it's removed and the bytes written plain: they're still in the buffer). A file
  across segments decides on its first megabyte, before any piece overwrites its input: one of Xcode's files
  (an `Assets.car` whose first megabyte compresses) differs from Apple's choice.
- Read-only files (0444) are created owner-writable and get their mode at the end: setting an extended attribute
  checks the file's mode, not the descriptor (`EACCES` otherwise).
- Links get their archived mode (18 of Xcode's are 0644) with `fchmodat(AT_SYMLINK_NOFOLLOW)`.

### What didn't work

- **Creating entries relative to their parent's descriptor** (`openat(parent, name)`, every directory kept open):
  3% slower, interleaved (8.28–8.40 s against 7.98–8.17 s). The name cache makes path lookups cheap, and opening
  each directory is one more call on the walker. Kept as `relativeToParents`, off.
- **More writers in the file system** (above), and fewer decoders without fewer buffers: decoders then fall behind
  (12 decoders: 9.7 s).
- **`clonefile` for duplicate files**: Xcode has 67,065 duplicates (59,140 distinct contents in 126,205 files, 0.87
  GB). Cloning keeps `decmpfs` and `UF_COMPRESSED`, but ran at 23,000 clones a second on 4 threads against 44,000
  files created, so it would save only the duplicates' compression (about 2 CPU-s). Not done.
- **LZFSE for the disk**: Xcode asks for LZBITMAP, which encodes at 381–391 MB/s a core here against LZFSE's 166–185
  (LZ4: 1,026–1,284, but no `decmpfs` type).

### Correctness checks

- 15 tests (`swift test`): archives Apple's `aea` and `aa` make at test time (every segment compression and checksum,
  16 KiB to 4 MiB segments, a certificate chain in the auth data), against trees with every kind of entry and size;
  Xcode-style streams the tests write (`AFT`), checked for `decmpfs` types; tampering (signature, cluster header,
  segment), truncation, another key, unsafe paths, a link planted before a file, overwriting.
- Xcode: every file compared with `aa extract`'s output through the kernel (0 differences in 10.43 GB), and `stat`
  of every entry (mode, size, link target) identical.

### Ideas not tried

- An LZBITMAP encoder in Swift: 27 CPU-s of Compression's encoder is the largest CPU cost after decoding. The format
  is now described in Bytes' RESULTS-lzbitmap.md; encoders were deliberately left for later.
- Writing files in an order that spreads the file system's work: tried later the same day (`--spread-directories`),
  60% slower; see the section above.
- Cold-cache runs (`purge` needs root).

## 2026-12-28: limits that describe another Mac

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. On this Mac a few allocation limits, set on the M3 Ultra, are missed: `SDK-aar-8P2E` 395 mallocs (limit 333), `SDK-tar-gz-8P2E` 369 (299), `StreamArchive-tar-1000files-8P2E` 181 (173), `StreamArchive-tar-4000files-8P2E` 196 (183). The committed code (`5d5003c`) misses the same ones here, so no change of these days is behind it. They
count what the workers' timing makes of a run (how many decoders take a unit, which buffers are reused). The limits stay as they are: raising them would hide a regression on the other Mac.
