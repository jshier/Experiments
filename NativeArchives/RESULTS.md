# NativeArchives: results

The archive layer's own benchmarks (`Benchmarks/NativeArchivesBenchmarks`, package-benchmark): catalogs, entry
selection, and link resolution over 170 K synthetic names shaped like Xcode.app's tree (fixed seed, the glob work's
generator in `~/Scratch/inspect-glob.noindex`, 112 bytes average). M3 Ultra (32 cores), macOS 27.3, Xcode's toolchain
(Swift 6.4.4). Other agents were building throughout: instructions and mallocs are the firm figures, times a sanity check.

```sh
cd Benchmarks                   # a package of their own since 2026-12-27
swift package --disable-sandbox benchmark baseline update NAME --no-progress
../../Tools/slim-baselines . && ../../Tools/bench-table . selection-before selection-after
```

## 2026-12-30: several archives side by side on 32 cores (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

`unwrap test A B C…`, by the bytes that count as one share of the machine (`ReadingAdmission.bytesPerShare`):

| | 1 MB | 4 MB | 8 MB | **16 MB** | 32 or 64 MB | Unwrap 1.5.0 |
|---|---:|---:|---:|---:|---:|---:|
| 154 cabinets | 0.038 s | 0.032 | – | **0.032** | 0.032 | 0.371 |
| 40 tarballs of 15 MB | 0.429 | 0.133 (95 MiB) | 0.126 (182 MiB) | **0.124 (349 MiB)** | 0.125 | – |

It stays. 8 MB would need half the memory for 1.6% more time.

`sevenZipCollisions` (d) failed since brew's 7-Zip became 26.07: its `rn` puts renamed folders in another order, and the test's model expected the old one. The test now reads the order from the archive.

## 2026-12-29: `list -j` without `JSONObject` and Foundation's dates (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

10,200 entries, instructions of the whole program: `many.zip` 300 M → 135 M (`list` without `-j`: 121 M), `many.7z` 385 M → 142 M. The same bytes on the 13,317 of 13,331 files that no other change of the day reaches.

## 2026-12-26: `test` of several archives side by side (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7–8)

`unwrap test A B C…` read one archive after another; of small ones, each a single stream, that is one core's work. `ReadingAdmission` now opens as many as there are
cores and memory for, and `OrderedOutput` prints as before (`ARCHITECTURE.md`, section 3). Nine alternated runs, the least of each:

| | Before | Now | `--decoders 1` |
|---|--:|--:|--:|
| DirectX's 154 cabinets: wall | 461 ms | **75 ms** | 460 ms |
| … CPU, peak memory | 0.44 s, 8 MB | 0.49 s, 44 MB | 0.44 s, 8 MB |
| Ten copies of a 1 MB RAR | 86 ms | **28 ms** | |
| One ZIP of 19,734 items (73 MB) | 53 ms | 51 ms | |
| Two ZIPs, a `.tar.gz`, and a `.tar.zst` of 52–73 MB | 537 ms | **300 ms** | |

One archive takes the way it took: the same instructions (2,046 M). `ReadingAdmissionTests`: the output of 26 archives (a slow one first; damaged, missing, unknown, and huge ones after it) equal to
one at a time's byte for byte on both outputs; Ctrl-C with a finished archive's failure behind an unfinished one; passwords in order on a terminal; shares, order, and memory.
The first and the third fail when the output's order and the password's turn are taken out.

## 2026-12-25: `list -j` on BytesJSON, the prompt on BytesTerminal (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load: counts only)

`unwrap list -j` of a tar of 40,000 entries: 1,843 M → 1,352 M instructions (−27%). The lines are the same, byte for byte, but for `\b` and `\f`, which were `\u0008` and `\u000c`
(compared on names with every escape, names that aren't UTF-8, links, and two archives at once).

The password prompt is `BytesTerminal`'s `PasswordPrompt`. Driven in a terminal by `expect`, `unwrap` ends as it did with a right password, an edited one, a wrong one and then the
right one, Ctrl-C (130), Ctrl-D (1), and `kill -INT` (130).

A ZIP's link listed without a target is read for its error, and its bytes are now among those progress expects.

## 2026-12-25: a ZIP's symbolic link that can't be read has no target

`ZipReading.catalog` kept whatever a link's data gave before it failed: with a wrong CRC, all of it. Such a link was then followed: `a -> x`
damaged to `a -> y` gave `y/f` for `a/f`, checked and without a word. Its catalog entry now has no target, so it leads nowhere, and reading the link
gives its error (before, "no contents"), as it does for a file. `UnreadableLinkTests`: a wrong CRC, a size past the data, another password.

## 2026-12-22: installer packages (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; other agents building, so instructions, one run each, not times)

`unwrap extract -d` against `pkgutil --expand-full`, release build, warm:

| Package | Stored | Items | `unwrap` | `pkgutil` |
|---|--:|--:|--:|--:|
| Xcode's CoreTypes | 313 MB | 564 | **5,736 M** | 9,460 M |
| Xcode's XcodeSystemResources | 170 MB | 3,499 | **13,959 M** | 15,898 M |
| Xcode's MobileDevice | 16 MB | 195 | **634 M** | 1,034 M |
| Xcode's MobileDeviceDevelopment | 180 KB | 31 | 102 M | **95 M** |
| 100 components of 4 files and 2 scripts | 163 KB | 1,302 | **1,654 M** | 14,030 M |
| one component of the same files | | 1,304 | **1,493 M** | 2,275 M |

Not ahead on the smallest: a launch of `unwrap` alone is about 60 M (`Unwrap/RESULTS.md`).

**What a component costs.** The same 1,300 items as one component and as 100 (200 payloads and scripts, each an extraction of its own), three runs each: 1,503–1,618 M
instructions against 1,607–1,632 M (3% apart), 6.5–7.2 MB of peak footprint against 7.6–12.1 MB. The instructions are the files' (APFS): a part's own set-up is about 0.3 M
and 88 mallocs (`Package-product-100`). Parts take turns, about 0.4 ms each of wall under load; running small ones side by side would give up one part's memory at a time: not done.

**Compared item by item** with `pkgutil --expand-full`: Xcode's four packages, and 15 of `TestData/installer-packages` in `InstallerPackageArchiveTests` (every form `pkgbuild`
writes, products of 1, 3, and 100, links, attributes, scripts only, empty): names, kinds, modes, sizes, contents, links, attributes, and flags are equal, and so are the times of
everything `pkgutil` doesn't leave at the time it ran. Differences, kept:

- Folders in a payload and symbolic links have the times they were packaged with, where `pkgutil` leaves some at the time it ran.
- No `com.apple.PackageKit.PayloadEncoding` attribute on components.
- **A hard-linked file over 8 GB is extracted; `pkgutil` leaves it out** (both names, and exits 0).
- A payload the XAR archive compresses too (`xar -c` without `--compression none`) is refused by name; `pkgutil` fails on it too, with folders made.

setuid, setgid, and sticky bits are cleared unless `--special-bits` asks, as `pkgutil` clears each of the three, on files and folders.

**`LargeSegmentedPayload`** is a cpio (gzip or `pbz`, as `Payload`) in which a file over 8 GB is cut into members of exactly 1 GiB under one name, the last with the rest, its
attributes' `._NAME` after them. Each member has an inode of its own, or a hard-linked file's one. Nothing marks them but the name repeated after a full member (a file of exactly
1 GiB is one full member). A file under 8 GB is one member whatever its size (1.5 GB seen). Listing doesn't know a joined file's size until it's read, and shows none.

Found on the way, both in Disk and both in 1.4.0, for `ditto`'s `.cpgz` as well: a folder's own attributes given by path (`._NAME`) were refused, its link count (every folder has
more than one) taken for other names; and a file given its resource fork by path lost its own modification time, since writing the fork changes it.

## 2026-12-22: split sets and 7z's added coders, whole programs (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; `Tools/compare-runs`, 5–9 rounds, under load: cycles are the figure to read)

`unwrap extract` against 7-Zip 26.06, 7-Zip-zstd 26.05-v1.5.7-R1, unar 1.10.7, and py7zr 1.0.0, each a process. "One" is
`--decoders 1 --writers 1` and `-mmt=1`. Cycles in millions, wall in seconds (10 ms steps):

| Archive | `unwrap`, all | `7zz`, all | `unwrap`, one | `7zz`, one | Other |
|---|--:|--:|--:|--:|--:|
| ZIP in 9 parts, 100 MB deflated | 479, 0.12 | 1,360, 0.38 | **476**, 0.12 | 1,380, 0.38 | unar 669, 0.19 |
| ZIP in 9 parts, 100 MB stored | 104, 0.03 | 126, 0.03 | **102**, 0.03 | 122, 0.03 | unar 170, 0.05 |
| ZIP `.z01`…, 200 MB in 12 parts | 582, 0.12 | 1,540, 0.43 | **572**, 0.14 | 1,520, 0.43 | unar 845, 0.24 |
| 7z in 9 parts, 100 MB LZMA2 | 234, 0.05 | 322, 0.09 | **234**, 0.05 | 303, 0.08 | unar 408, 0.11 |
| 7z in 9 parts, 100 MB stored | 98, 0.03 | 123, 0.03 | **99**, 0.03 | 123, 0.03 | unar 167, 0.05 |
| 7z Zstandard, 100 MB | 362, 0.09 | 399, 0.11 | **356**, 0.08 | 398, 0.11 | py7zr 767, 0.22 |
| 7z Brotli, 100 MB | 956, 0.03 | 1,030, 0.04 | 892, 0.23 | **884**, 0.24 | py7zr refuses it |
| 7z LZ4, 100 MB | 324, 0.03 | 362, 0.03 | **220**, 0.05 | 304, 0.08 | |
| 7z Zstandard, 1,000 small files | 433, 0.03 | 271, 0.07 | 279, 0.07 | **268**, 0.07 | |
| 7z Brotli, 1,000 small files | 499, 0.04 | 296, 0.08 | 310, 0.08 | **297**, 0.08 | |
| 7z LZ4, 1,000 small files | 442, 0.03 | 272, 0.07 | **284**, 0.07 | 291, 0.08 | |

Not ahead in cycles on one thread: Brotli's large folder (1%, a tie), and a thousand small files in Zstandard and Brotli (4%,
the same wall). The small files' gap isn't the coders': the same tree in LZMA2 is 300 against `7zz`'s 292, and starting
`unwrap` takes 35 M cycles where starting `7zz` takes 26 M. On every core the writers spend more cycles to halve the wall.

## 2026-12-21: decoders from a description of the machine (M3 Ultra 24P+8E, 256 GB, macOS 27.3, idle; `Fixtures/DecoderWidths`)

Each format asks `ArchiveOptions.resources` for its decoders and memory (ARCHITECTURE.md, §2; the sweeps
behind the rules are below). Old defaults (32 decoders; 24 for 7z and RAR) against
new, medians of 3–5 rounds, the two builds alternated twice (the mean of the two here; Xcode once):

| Archive | | Time, ms | CPU, ms | Peak, MB |
|---|---|--:|--:|--:|
| `.lz4` with a content checksum, 212 MB | verify | 21.4 → 21.2 | 104 → 82 | 355 → 165 |
| The same, 1,060 MB | verify | 101 → 99 | 496 → 420 | 382 → 176 |
| `.lz4` without one, 1,060 MB | verify | 18.6 → 18.7 | 434 → 424 | 393 → 395 |
| `.zst`, 1,060 MB | verify | 35.6 → 36.3 | 816 → 817 | 355 → 321 |
| `.aar`, LZFSE | verify | 25.4 → 25.6 | 736 → 736 | 634 → 634 |
| ZIP | verify | 60.8 → 60.7 | 1,017 → 1,018 | 42 → 43 |
| 7z, LZMA, a folder a file | verify | 509 → 483 | 6,745 → 7,231 | 491 → 482 |
| RAR5, 28 volumes | verify | 145 → 123 | 3,365 → 3,709 | 46 → 58 |
| `.zst`, 212 MB, one file | extract | 29.4 → 28.3 | 188 → 174 | 253 → 108 |
| `.zst`, 1,060 MB, one file | extract | 156 → 149 | 971 → 880 | 290 → 111 |
| `.lz4`, 1,060 MB, one file | extract | 148 → 148 | 655 → 561 | 316 → 103 |
| `.aar`, LZFSE | extract | 127 → 127 | 892 → 834 | 357 → 218 |
| `.aar`, zlib | extract | 129 → 126 | 1,194 → 1,140 | 359 → 253 |
| `.aar`, LZMA | extract | 280 → 274 | 7,318 → 7,374 | 355 → 355 |
| 7z, LZMA, a folder a file | extract | 479 → 480 | 7,458 → 7,652 | 610 → 1,013 |
| 7z, 64 MiB dictionaries | extract | 1,021 → 1,021 | 14,341 → 14,356 | 1,115 → 1,100 |
| RAR5, 28 volumes | extract | 367 → 372 | 4,531 → 4,526 | 117 → 108 |
| Xcode 27.3 RC `.xip` | verify | 1,560 → 1,570 | 48,573 → 48,565 | 2,402 → 2,403 |
| The same | extract | 10,266 → 10,162 | 144,138 → 144,736 | 1,447 → 1,452 |

Extracting 7z with every core rather than the performance ones gains nothing here for 400 MB more. It stays because an
M1's efficiency cores should be a larger part of its decoding (4 of 8; estimated, not measured), and its budgets (768 MiB with 8 GB) are
smaller than the old ones. `DescribedMachineTests` extracts nine archives (AAR, AEA, ZIP, 7z, RAR) as one core with 1 GB, as an M1 with a
10 MB/s disk, and as a 36-core machine: the trees are this machine's.

### The sweeps behind the rules

Milliseconds by the number of decoders, same machine and day, unless a row says otherwise.

**Verifying (nothing written)**

| Input | 4 | 8 | 16 | 24 | 32 | Limit |
|---|---|---|---|---|---|---|
| zstd, 512 KiB frames | | | 48.3 | 37.8 | 36.4 | cores |
| zstd, 4 MiB frames | | | 55.4 | 39.8 | 35.4 | cores |
| lz4, 4 MiB blocks, content checksum | 101 | ~101 | ~101 | ~101 | ~101 | XXH32, in order |
| lz4, 64 KiB blocks, content checksum | 116 | ~105 | ~105 | ~105 | ~105 | XXH32 (6: 104.8) |
| lz4, no content checksum | | | 24.1 | 19.0 | 18.7 | cores |
| `.aar` lzfse / zlib / lzma, 4 MiB | | | 41.8 / 62.9 / 411 | 28.6 / 42.6 / 274 | 24.8 / 35.7 / 243 | cores |
| 7z LZMA files / bzip2 | | | 612 / 376 | 507 / 321 | 480 / 303 | cores (24 today) |
| RAR5, 28 volumes' streams | 832 | 428 | 218 | 148 | 129 | cores (24 today) |
| ZIP, Silesia ×5 / SDK tree | | / 8.8 | 65.7 / 4.8 | 57.8 / 3.6 | 60.8 / 3.2 | cores; largest entry |
| Xcode 27.3 RC `.aea` / `.xip` | | | 3197 / 2676 | 2167 / 1818 | 1871 / 1599 | cores |

Small inputs are limited by their units (4 MB: flat), which the sources already count. The lz4 content checksum costs
29% more CPU at 32 decoders than at 4 (381 → 492 ms) for nothing.

**Extracting**

| Input | 1 | 2 | 4 | 6 | 8 | 12 | 16 | 24 | 32 |
|---|---|---|---|---|---|---|---|---|---|
| zstd to one file | 662 | 340 | 171 | 121 | 124–152 | 134 | 148 | 153 | 145 |
| zstd to one file, 212 MB | | | | | 23.2 | | | | 29.1 |
| lz4 to one file, 212 MB | | | 24.3 | | | | | | 26.8 |
| bzip2 / xz to one file, 212 MB | | | | | | | | 59.5 / 83.3 | 50.0 / 78.2 |
| `.aar` lzfse, 120 files | 609 | 315 | 166 | 132 | 128 | 130 | 125 | 128 | 126 |
| `.aar` zlib, 120 files | 900 | 478 | 248 | 171 | 134 | 124 | 124 | | |
| `.aar` lzma, 120 files | | | | | 822 | | 424 | 303 | 290 |
| tar.zst, 120 files | | | 181 | | 130 | 133 | 131 | 126 | 128 |
| 7z LZMA / bzip2 | | | | | 843 / 536 | | 563 / 347 | 486 / 305 | 472 / 301 |
| zstd to one file, on a ~1 GB/s disk image | 1076 | 1029 | 1048 | | 1024 | | 1019 | | 1018 |

The SDK tree (thousands of small files) varies 20–40% between runs with no trend by width.

**Peak memory** (a process each, MB, at 4 / 16 / 32): verifying zstd 4 MiB frames 54 / 185 / 343; xz 24 MiB blocks
206 / 623 / 1181; `.aar` 16 MiB blocks 303 / 1136 / 1284 (its budget); 7z extraction 262 / 536 / 905.

**What they say**

1. A width isn't a property of the format: it's the ratio of **whatever consumes the decoded bytes in order** to **one
   core's decoding rate**. With nothing in order, every core helps, efficiency cores included (+3–16% speed for 6–12%
   more CPU). Yesterday's "zstd peaks at 16–24" didn't reproduce through the real client.
2. In-order stages found: LZ4's content checksum (~10.5 GB/s), one file's writes (~8.5 GB/s on this SSD), and a tree's
   writes (~8.5 GB/s of large files, 5 lanes).
3. The first is a ratio of two things a core does, so it carries across chips. The disk's isn't, and must be observed.
4. Too many decoders cost 5–25% time at worst, plus CPU and memory. Too few cost time in proportion. Estimates err high.

One core's decoding rates here (GB/s, decoded bytes over CPU time): lz4 2.4–2.8, lzbitmap 3, lzfse 1.7, zstd 1.4,
zlib 1.2, RAR5 0.3, bzip2 0.16, LZMA/xz 0.15.

**More, for what a review found missing** (extraction):

| Input | 6 | 8 | 12 | 16 | 24 | 32 | |
|---|---|---|---|---|---|---|---|
| Xcode 27.3 RC `.xip` | 11,247 | | 10,061 | 9,849 | 10,007 | 9,774 | one run each; an earlier 12,240 at 32 didn't repeat |
| RAR5, 28 volumes | | 361 | | 404 | 405 | 392 | 8 runs from 16 |
| 7z LZMA | | 843 | | 560 | 487 | 474 | 8 runs from 16 |
| ZIP, Silesia ×5, by writers | | 148 | | 141 | 138 | 133 | within the noise: ZIP's writers stay as they are |

Corrections: ZIP verification and archives of a few large blocks don't gain from efficiency cores (their largest item, or
their count, decides). Extracting 7z at 32 rather than 24 gains 3% for about a third more memory, which its budgets bound.

**From building it:**

1. **Dictionaries stay at 1 GiB here** (32 MiB a core rather than 64; at most memory / 16, at least 256 MiB). At 2 GiB
   `dict64.7z` took 1,052 ms against 1,025, for 1.7 GB rather than 1.1.
2. **Memory limits 7z's and RAR's decoders too.** With 1 GiB and all 32 cores the same archive took 1,109 ms: the
   budget runs about 16 of its decoders at once, and some of those turns fell to efficiency cores. Where the average
   decoder's memory means the budget can't run them all, only as many as it runs, or the performance cores if that's
   more, are started (`archiveDecoders(into:each:within:)`). RAR's verification doesn't use it: its windows aren't known
   before it starts.
3. **The write rate counts whole files too.** Only pieces of large files were timed at first; with whole files written
   beside them, a disk doing 6–14 GB/s read as 2.2–4.9, and the next extraction ran 4–7 zstd decoders for 13 (13–29%
   slower). Timed together, mixed trees read 6.0–13.7 GB/s here and 0.9–1.5 on the disk image. The better of the last two
   windows of 1 GiB stands. Xcode's files are stored compressed (attributes, not plain writes), so it gives no rate.
4. The look-ahead of a capped LZ4 stream isn't cut with its decoders: 78 MiB at most, and memory halved anyway.

**Other Macs**

`hw.perflevel0` isn't "the performance cores" any more (sysctl values from a public gist,
https://gist.github.com/chockenberry/1d08129bdf41bfb70e98c3a75ce74578):

| | Level 0 | Level 1 |
|---|---|---|
| M4 Max | 12 Performance, clusters of 6 | 4 Efficiency |
| M5 | 4 Super (or "Performance", older macOS) | 6 Efficiency |
| M5 Pro | 5 or 6 Super | 10 or 12 Performance, clusters of 5 or 6 |
| M5 Max | 6 Super | 12 Performance, clusters of 6 |

So `DiskDefaults.writers` is 6 on an 18-core M5 Max, and `fileSystemWidth` 2. No M5 Ultra values are known; the
description reads however many levels there are.

Since then the memory was measured again on 32 cores (`../Native7z/RESULTS.md` and `../NativeAEA/RESULTS.md`, 2026-12-30 and 31). Not measured: any other kind of Mac. The speed of an M5's performance cores against its super cores (0.7) is an assumption.
`swift run -c release decoder-widths --width default 4 8 … -- ARCHIVES` (`Fixtures/DecoderWidths`) repeats the sweep.

## The inspector's tree and catalog feed (2026-12-19, inspector)

`ArchiveTree` (built on `PathClaims`: nodes are claim records plus links and totals) and `CatalogFeed` (batches of
1,024 rows published from `ArchiveCatalog.append`), for Unwrap's inspector (`Unwrap/DESIGN.md`, "The inspector: data,
extraction, outline, search"). One run, Apple M3 Ultra, other agents building (load 2–6): instructions and mallocs firm, times rough.

| Benchmark | Instructions | Mallocs | Wall (p50) |
|---|---:|---:|---:|
| Catalog append 170K | 1,120 M | 510 K | 45 ms |
| Catalog append 170K feed | 1,211 M (+8%) | 512 K (+166 batches' arrays) | 52 ms |
| Tree build 170K | 542 M | 78 | 58 ms |
| Tree append 170K in 1,024-row batches | 544 M | 258 | 62 ms |

- The 170 K names make 297,808 nodes (1.75 a name: Xcode's tree implies many folders; 11,584 names repeat and are
  counted as duplicates). Memory: 54 bytes a node in the tree's arrays (links, child count, kind, mode, five totals) plus
  the claims' 16-byte record and their table's 8-byte slots (reserved at 4 × entries: about 28 bytes a node here), about
  98 bytes a node, 29 MB for Xcode: twice the plan's 12–15 MB estimate (which counted one node per entry and no table).
- Allocations don't grow per entry: arrays double (78 for the whole catalog; 258 appending batches, whose arrays aren't
  reserved up front). Both are gated at 600 mallocs.
- A feed costs 91 M instructions (535 a row: each row copied into its batch once) and a lock per 1,024 rows; with
  `feed` nil it's one nil check per row. Not yet A/B'd: `Catalog append 170K` reads 1,120 M and 510 K mallocs here
  against 781 M and 170 K in "Link claims" below (an older tree, other changes since); whether the nil check, the
  `feeder` field, or the fixture's `append(_ names:)` refactor moved it needs an interleaved old/new run.
- The tree costs 3,190 instructions an entry; claims alone are 157 M (`LinkResolver init 170K`), so the tree's own work
  (node arrays, links, totals up the parent chain, O(depth) an entry) is 385 M, the larger part. Not optimized yet.

## One file out of Xcode: 8,315 allocations for the whole process (2026-12-19, last)

Followups item 17. `unwrap extract -d DIR Xcode_27.3_Release_Candidate.aea -- '…/MacOSX.sdk/SDKSettings.json'`
(167,552 entries; release build), under `Tools/allocations` on an idle machine: 8,315 heap allocations made in the
whole run, 1,942 live at exit, 1.12 GB allocated (the segment buffers: decoders' outputs and the window). Nothing scales
with the entries walked: about 1,500 are swift-argument-parser's (`ArgumentDefinition`, `(Name, Int)` arrays,
`String` arrays), the rest runtime metadata, tasks, and the extraction's fixed structures. The selector table and the
walk's claims allocate nothing per entry (`Selection: a table of exact names`, below; NativeAEA's walker reuses its
buffers).

## Bytes' primitives instead of local copies; overlapped selectors (2026-12-19, later)

Baselines `bytes14-before` → `bytes14-after` (M3 Ultra 24P+8E, macOS 27.3, one agent building between runs).
`SelectorTable.register` is Bytes' new `CRC32.updateRegister(_:bytes:)` (two `crc32x` per 16 bytes, then
`crc32x`/`w`/`h`/`b`; the ACLE import gone, other CPUs take Bytes' own fallback); `SIMDSearch.lastSlash`, the
subtree walk's deep-ancestor scan, and `PathClaims.lastSlash` are Bytes' `RawSpan.lastByteOffset(of:in:)`;
`CaseFolding.lowercaseASCII` is `ByteLanes.asciiLowercased`; `ScalarSearch` (the glob matcher's byte-at-a-time
comparison) is gone, the hard-case tests checking against `SelectorReference` as before. The subtree walk's CRC loop is
the same 8 instructions per 16 bytes (`ldp`, two `crc32x`; `Tools/loops … 'EntrySelection\.exactMatchInSubtrees'
--require crc32x` passes); the `-i` fold loop is 5 instructions, `vector128`.

| Benchmark | Instructions before | after | Mallocs |
|---|---:|---:|---:|
| Match exact 1 | 20.0 M | 20.0 M | 0 |
| Match exact 10K | 38.0 M | 38.0 M | 0 |
| Match exact 150K | 50.0 M | 50.0 M | 0 |
| Match exact 10K -i | 74.0 M | 71.0 M | 0 |
| Match subtrees 10 folders | 97.0 M | 96.0 M | 0 |
| Match subtrees 10K exact | 137 M | 137 M | 0 |
| Match subtrees 10K exact -i | 162 M | 160 M | 0 |
| Match glob \*\*/\*.json | 34.0 M | 34.0 M | 0 |
| Match glob 100 mixed | 142 M | 142 M | 0 |
| LinkResolver init 170K | 160 M | 157 M | 4 |
| LinkResolver resolve 10K | 181 M | 181 M | 90,000 |

No row rose. Also: a selector whose every match another selector took first (`c*` after `caf*`; `d` after `d/sub`
where `d` has no entry) is no longer reported unmatched (`EntrySelection.creditOverlaps(_:names:)`): after the walk,
only when something is unmatched and there's more than one selector, the unmatched selectors are compiled alone and
the names taken matched against them; nothing changes per entry but a stream walk's filter keeping the selected names
(an `ArchivePath` each, with two or more selectors). The `Match` rows don't reach it.

### Link resolution without allocations (2026-12-19, later)

Baselines `resolve-before` → `resolve-after` (M3 Ultra, other agents building). `PathClaims.resolve` took its sources as
`[[UInt8]]` (the caller's copy of the path in an outer and an inner array, a link's folder copied too), copied them
again into a stack of `(bytes, offset)`, built the path in an array (`reserveCapacity(256)`) with an array of component
starts, and copied every link's target (plus `bytes + [0x2E]` for a trailing `/`): 8 mallocs per resolve. Now its
sources are views (the path given, the link's folder as a prefix of its name, targets in the catalog's or
`WalkLinkTargets`' storage, which outlive the call) on an `InlineArray<34, Source>` (`maximumHops` + 2), a trailing
`/` target's `.` a flag only the "anything left?" check reads, the path resolved in a 1,024-byte
`withUnsafeTemporaryAllocation` (`maximumPathLength` + 1, on the stack), and `..` finds the last component's start
with Bytes' `RawSpan.lastByteOffset(of:in:)` instead of a starts array (every component resolved is a folder). Only
`.unclaimed`/`.impliedFolder` results and a recording trace (unmatched selectors' hints) copy the path out.
`Tools/calls --target NativeArchives NativeArchives resolve --callee swift_allocObject` shows only those copies.

| Benchmark | Instructions before | after | Mallocs before | after | Time before | after |
|---|---:|---:|---:|---:|---:|---:|
| LinkResolver resolve 10K | 167 M | 53.0 M | 80,000 | 0 | 9.36 ms | 3.55 ms |
| LinkResolver init 170K | 157 M | 157 M | 4 | 4 | 11.6 ms | 11.3 ms |

Every `Match` row unchanged (instructions and zero mallocs). `LinkResolver resolve 10K` now carries the zero-malloc
threshold. `LinkResolutionDifferentialTests` checks the outcome and trace of every query against the replaced
algorithm (kept in the test): 100 random catalogs with `..`, `.`, empty components, trailing-`/` and absolute targets,
loops, chains of 28–36 links, targets around 1,023 bytes, NFC/NFD names; it fails when the trailing-`/` flag is
dropped.

## Selection: a table of exact names (2026-12-18)

`EntrySelection` held exact selectors in a `[ArchivePath: Int]`, hashing each name with SipHash (about 880
instructions for a 112-byte name, even for one selector), and walked `.subtrees` ancestors by making an `ArchivePath`
per level and hashing each prefix from its start. Now (`SelectorTable.swift`):

- Exact names in one byte arena, keys as offset and length, an open-addressing table (load ≤ 0.5, slots of hash and
  key index) found by CRC-32 (`Bytes.CRC32`: `crc32x`, 8 bytes an instruction) and one `memcmp` where the hash matches.
- A bitmap of the names' lengths: a name or ancestor of a length no selector has isn't hashed or looked up.
- `.subtrees`: one forward pass finds the slashes (Bytes' SIMD scan) and continues the CRC only up to prefixes of a held
  length (32 kept; deeper ancestors are hashed on their own), then the ancestors deepest first; no `ArchivePath` per
  level.
- Construction: no array per selector for its normalization forms (an ASCII path appends only itself), so building
  allocates 8 times whatever the count (the table's three blocks, the forms' arrays); a non-ASCII selector still costs
  Foundation's NFC and NFD strings.

Semantics unchanged (NFC/NFD forms, a glob is also its unescaped literal, literal paths never glob, first selector of a
name wins); a differential probe against the dictionary and `parent` walk (depths to 45, doubled slashes) agreed.

Every name of the catalog (170 K) per iteration for the `Match` rows; instructions per name in the last column.

| Benchmark | Instructions before | after | Mallocs before | after | Time before (µs) | after | Instr./name after |
|---|---:|---:|---:|---:|---:|---:|---:|
| Catalog append 170K | 781 M | 781 M | 170,000 | 170,000 | 38,900 | 38,800 | |
| Selection build 10K exact | 59 M | 28 M | 10,000 | 8 | 4,330 | 1,600 | |
| Selection build 150K exact | 891 M | 414 M | 150,000 | 8 | 69,300 | 24,400 | |
| Selection build 150K exact 10% non-ASCII | 1,880 M | 1,363 M | 336,000 | 171,000 | 124,000 | 73,300 | |
| Match exact 1 | 149 M | 21 M | 0 | 0 | 14,600 | 899 | 124 |
| Match exact 10K | 153 M | 45 M | 0 | 0 | 16,200 | 4,430 | 265 |
| Match exact 150K | 151 M | 56 M | 0 | 0 | 16,400 | 4,540 | 329 |
| Match subtrees 10 folders | 1,230 M | 141 M | 0 | 0 | 95,600 | 14,600 | 829 |
| Match subtrees 10K exact | 1,096 M | 205 M | 0 | 0 | 87,700 | 19,100 | 1,206 |
| Match glob **/*.json | 163 M | 35 M | 0 | 0 | 14,600 | 1,330 | 206 |
| Match glob 100 mixed | 265 M | 145 M | 0 | 0 | 20,400 | 9,240 | 853 |
| LinkResolver init 170K | 171 M | 806 M¹ | 2 | 4¹ | 17,100 | 84,000¹ | |
| LinkResolver resolve 10K | 209 M | 198 M¹ | 90,000 | 80,000¹ | 12,900 | 13,400 | |

¹ Not this change: another session changed `Links.swift` and the read path (`PathClaims`) between the two runs.

Matching allocates nothing (thresholds of 0 mallocs on every `Match` row). A loop over the catalog alone (`path(at:)`,
its arena's retain and release) is most of `Match exact 1`'s 124 instructions a name; `Match exact 150K`'s extra is the
CRC of 112 bytes and the compare of the 151 K names that match. The glob rows now cost what the scratch `GlobSet`
measured (`**/*.json` 11 M, 100 mixed 117 M instructions) plus that loop: the glob's literal is no longer SipHashed per
name. `matchMatchingSelector` calls only `CRC32._update`, `memcmp`, and `GlobSet.firstMatch` (`Tools/calls`): no
retain, release, or allocation.

Not changed here: `ArchiveCatalog.append` copies each name into an `Array` before normalizing it (one malloc per entry,
170 K); `LinkResolver.resolve` makes arrays per call (9 mallocs a resolve) and its name index is a SipHash dictionary
(the same table would serve it).

## Link claims: `LinkResolver.init` back down (2026-12-19)

`LinkResolver.init` now builds `PathClaims` (the first entry of a path claims it, and its folders as folders only
implied): every name and each of its unclaimed folders in an open-addressing table, CRC-32 with a keyed fallback,
NFD folding, folders claimed only up to 1,023 bytes. That made it 257 M instructions (171 M when it was a name
index alone). The fixture's names come in random order and no folder is an entry, so the last entry's parent
(`knownFolder`) rarely matches: most names look their parent up, and 0.7 folders a name are claimed. Profile and
`Tools/calls` showed: the folder walk hashing each unclaimed prefix twice; `lastSlash` a byte loop from the end beside
an 8-byte-word ASCII pass; the parent hashed even when it was known; `arenas[last] !== path.arena` per name (an
`[NameArena]` element read: bridging checks, retain, release); `isNamedFork` reading a lazy global per name; and the
table growing once (512 K to 1 M slots, every claim placed again, the new slots stored one by one by
`Array(repeating:)`).

Now: one 16-byte-lane pass per name finds the last `/` and checks ASCII (`ByteLanes`); the parent is hashed only on a
`knownFolder` miss (the name's CRC continues it), else the name once; unclaimed folders' hashes are kept (16 levels) for
their inserts; the arena check is an `ObjectIdentifier` compare; the named-fork test reads the last 8 bytes as a word
first; the table is zeroed by one `memset` and sized for a folder per entry (4 × entries slots at load ≤ 0.5), so it
doesn't grow for this fixture. Keyed fallback, NFD folding, and the 1,023-byte cap unchanged; the suite passes.

| Step | LinkResolver init 170K | Mallocs |
|---|---:|---:|
| Name index alone (before claims) | 171 M | 2 |
| Claims, round 2 | 257 M | 3 |
| One pass per name, parent hashed on a miss, hashes kept | 202 M | 3 |
| Arena check by identifier | 199 M | 3 |
| Zeroed by `memset` (table still grows) | 191 M | 3 |
| Sized for a folder per entry (no growth) | 178 M | 2 |

| Compact layout: 8-byte slots over 16-byte records (below) | 184 M | 4 |
| No arena retained per name | 177 M | 4 |

(The middle rows are whole-process instruction deltas scaled to one init; the first two and the last are the
benchmark's: 177 M, 4 mallocs, 12.9 ms against 22.6 ms at 257 M.) `LinkResolver resolve 10K` 174 M → 170 M;
`Match subtrees` rows unchanged (141 M, 205 M).

The 24-byte slots sized at 4 × entries (178 M) doubled memory, so the table is now compact: slots of 8 bytes (the
claim's 32-bit hash and its index in a dense array plus one; 0 is empty, so one `memset` makes an empty table), the
claims in that array in claim order as 16-byte records (name pointer, length with the folder flag in its top bit,
claimant). A probe compares the slot's hash before reading a record. Growing re-places only the 8-byte slots by their
stored hashes; the records grow ×2 on their own (`Array`), never re-placed; the keyed switch hashes every record again.
Slots presized at 4 × entries (load ≤ 0.5), records at 1 × entries.

Memory (power-of-two slot counts):

| Layout | Slots | Records | 195 K entries, folders are entries (claims ≈ entries) | This fixture (≈ 1.7 claims an entry) |
|---|---|---|---:|---:|
| Round 2: 24-byte slots, 2 × entries presized | 24 B each | — | 12 MB (63 B an entry) | 24 MB after growing (123 B) |
| 24-byte slots, 4 × entries | 24 B each | — | 24 MB (123 B) | 24 MB (123 B) |
| Now: 8-byte slots, 4 × entries; 16-byte records | 8 B each | 16 B a claim | 8 MB + 3.1 MB = 11 MB (57 B) | 8 MB + 6.2 MB = 14 MB (73 B) |

The 4 mallocs are the slots, the records, the records' one growth for this fixture's folders, and the `arenas` array.

Still 6 M over the name index's 171 M: the claims do work the index didn't (each unclaimed folder is claimed; a missed
parent is a second lookup with a `memcmp`; an append per claim). Left: Robin Hood placement would allow a load of 0.75
(fewer slots) under the keyed-fallback threshold.

## Subtree matching in one pass; CRC inline (2026-12-19)

Inspect follow-ups, items 2 and 3. Baselines
`links-match-before` and `links-match-after`, one run each, other agents building throughout (instructions and
mallocs are the figures; times a sanity check).

**Where it went.** Every hash in `SelectorTable` and `PathClaims` was a `CRC32.checksum` call: `_update`, then
`_hardwareUpdate`'s `BytesReader` and its fold threshold, about 25 instructions before the first byte, paid per name,
per parent, per unclaimed folder, and (subtrees) per held prefix. The subtree walk also called `SIMDSearch.firstSlash`
once per component (13 a name here).

**Now.**

- `SelectorTable.register(_:_:from:to:)`: the CRC-32 register continued inline with the CRC32 instructions, 16 bytes a
  step (two `crc32x` on one `ldp`), then `crc32x`/`w`/`h`/`b` for the tail; the same values as `CRC32` (hashes are
  unchanged). Bytes has no inlinable word step (its `updateRegister(_:byte:)` is per byte), so this is the consumer's
  prototype on the ACLE intrinsics (`import _Builtin_intrinsics.arm.acle`, one instruction each); proposed for Bytes
  as `CRC32.updateRegister(_:word:)`.
- Subtrees: one pass, sixteen bytes a load (the last overlapping, slashes already seen masked off), gives every `/`
  as a nibble mask (`ByteLanes.matching(_:).nibbleMask`, one bit kept per byte); at each `/` whose prefix length an
  exact name has (the length bitmap), the CRC is continued from the last such prefix and the table probed once.
  Without globs the deepest hit is the answer (nothing kept per ancestor, no 32-ancestor limit); with globs
  (`globMatchInSubtrees`, out of line) the ancestors are kept for the deepest-first walk as before.
- `LinkResolver.init` needed nothing else: the inline CRC alone takes it under the name index's 171 M.

**Model (instructions a name, 112 bytes, 13 slashes).** The catalog loop alone is ~118 (`Match exact 1`). The pass:
7 loads × ~15 (load, `cmeq`, `shrn`, mask, loop) ≈ 105; each `/` ~10 (`rbit`/`clz`, clear, the length bit) ≈ 130;
each held prefix a CRC catch-up (~1 instruction a byte-pair plus a 3-step tail) and one probe (~20). 10 folders (≈ 1–2
held prefixes, ~115 bytes deep): ≈ 118 + 105 + 130 + 150 ≈ 500 → target ≤ 90 M. 10 K exact (nearly every prefix
length held, ~12 probes): ≈ 118 + 105 + 130 + 100 (CRC) + 12 × 20 + 60 (whole name) ≈ 750 → target ≤ 130 M. (The
plan's "half" assumed the probes were the cost; the slash pass and per-slash bookkeeping are now most of it. The model
written before implementing said 365 and 685: it priced a held prefix's CRC catch-up at its `crc32x` alone, without
the loop and tail, and under-counted the held prefixes of the 10 folders' lengths.)

| Benchmark | Instructions before | after | Mallocs before | after | Time before (µs) | after | Instr./name after |
|---|---:|---:|---:|---:|---:|---:|---:|
| Match exact 1 | 21 M | 20 M | 0 | 0 | 897 | 918 | 118 |
| Match exact 10K | 45 M | 38 M | 0 | 0 | 4,400 | 4,500 | 224 |
| Match exact 150K | 56 M | 50 M | 0 | 0 | 4,440 | 4,340 | 294 |
| Match subtrees 10 folders | 140 M | 97 M | 0 | 0 | 14,500 | 6,460 | 571 |
| Match subtrees 10K exact | 205 M | 137 M | 0 | 0 | 18,800 | 11,500 | 806 |
| Match glob **/*.json | 35 M | 34 M | 0 | 0 | 1,330 | 1,360 | 200 |
| Match glob 100 mixed | 145 M | 142 M | 0 | 0 | 8,880 | 9,550 | 835 |
| LinkResolver init 170K | 177 M | 160 M | 4 | 4 | 12,000 | 11,900 | |
| LinkResolver resolve 10K | 170 M | 167 M | 80,000 | 80,000 | 8,710 | 9,310 | |

Match counts unchanged (2,235 and 20,692 names for the subtree rows). Subtrees: −31% and −33% instructions, short of
the model by ~70 and ~55 instructions a name (the model's per-load and per-slash figures are estimates; not profiled
further here). `LinkResolver init` 160 M (target ≤ 171 M); memory per entry unchanged (57 B: slots and records as
before); its 4 mallocs unchanged (records still grow once for this fixture's 0.7 folders an entry; presizing them to
1.7 × entries would raise memory per entry for archives whose folders are entries, so they stay at 1 ×).

Checks: `Tools/loops` on `exactMatchInSubtrees`: the pass's loop is `vector128` (`cmeq.16b`, `shrn.8b`), the CRC
catch-up `crc32x` 16 bytes a step. `Tools/calls` on the match path (`selectorInSubtrees`, `matchInSubtrees`,
`exactMatchInSubtrees`, `matchMatchingSelector`): only `memcmp`, `GlobSet.firstMatch`, and the split walks; no
`swift_retain`, `swift_beginAccess`, or allocation (a first version with a nested `visit` function capturing the
pass's state had three `swift_beginAccess` calls a name). Tests: `ContentsTests.subtreeWalkAtLaneEdges` (names of
2–65 bytes with slashes at every lane edge, 40 components, NFC/NFD, with and without globs, against a reference walk
over prefixes matched as entries) fails with the mask's lane 15 dropped.

Left: Robin Hood dropped (plan); the per-slash length check could become a mask per load (the bitmap's 16-bit
window) if the slash bookkeeping proves the remaining cost; `ScalarSearch`/`SIMDSearch.firstSlash` keep their other
users (item 14 moves slash search to Bytes).

## Step 6's timings: every format against the system's and Homebrew's tools (2026-11-27, M1 Max)

The archive layer's first whole-archive comparison, when `nunarchive` (now `unwrap`) gained single compressed files,
tar, cpio, the Mac encodings, and 7z. M1 Max, idle (Spotlight quiet first), after the step's review fixes; `hyperfine`
means of 2–3 runs (± σ where it's over 5%), warm cache, every output into a fresh directory on the same SSD (driver
`~/Scratch/archives-measure.noindex/time-all.sh`). Corpora: A (many files, a few GB), B (100 MB of text), C (1 GB,
half text, half random). **Every format beat every system tool and every Homebrew tool, on every row.**

| Single files | nunarchive | Others |
|---|---:|---|
| `big.bin.xz` (`xz -T0`, multi-block) | **277 ms** | `xz -dc` 963, `compression_tool` 2,386 |
| `text.txt.xz` | **63** | `xz -dc` 121 |
| `big.bin.bz2` (`bzip2 -9`) | **1.95 s** | `pbzip2 -dc` 29.4, `bzip2 -dc` 30.8 |
| `big.bin.pbzip2.bz2` | **2.67 s** | `pbzip2 -dc` 3.70 |
| `big.bin.pzstd.zst` (pzstd's frames) | **189 ms** | `pzstd -dc` 242, `zstd -dc` 798 |
| `big.bin.gz` | **762** | `libdeflate-gunzip` 871, `gzip -dc` 1,144 |

| 7z (`7zz x`) | nunarchive | `7zz` |
|---|---:|---:|
| A solid / non-solid | **1.05 s** / **1.22 s** | 2.22 / 3.96 |
| B solid / non-solid | **94 ms** ± 14% / **75** | 153 / 277 |
| C solid / non-solid | **256** / **263** | 368 / 366 |

| tar | nunarchive | `/usr/bin/tar` | `gtar` | Homebrew's `bsdtar` |
|---|---:|---:|---:|---:|
| A `.tar` / `.gz` / `.xz` / `.zst` / `.bz2` | **0.99 / 0.94 / 1.05 / 0.94 / 1.22 s** | 9.9 / 10.1 / 11.5 / 10.2 / 14.2 | 3.2 / 3.3 / 3.2 / 3.7 / 6.0 | 5.0 / 5.3 / 6.6 / 5.5 / 9.0 |
| B `.tar` / `.gz` / `.xz` / `.zst` / `.bz2` | **57 / 249 / 124 / 249 / 624 ms** | 231 / 379 / 848 / 342 / 9,466 | 228 / 423 / 313 / 360 / 9,401 | 86 / 354 / 879 / 298 / 9,403 |
| C `.tar` / `.gz` / `.xz` / `.zst` / `.bz2` | **174 / 764 / 267 / 768 ms / 2.02 s** | 728 / 1,153 / 2,480 / 1,056 / 29,752 | 706 / 1,262 / 887 / 1,097 / 30,113 | 249 / 1,085 / 2,613 / 913 / 29,741 |

| cpio | nunarchive | `cpio -i` | `ditto -x` (`.cpgz`) |
|---|---:|---:|---:|
| A `.cpio` / `.cpgz` | **1.01 s** / **1.02 s** | 1.85 | 11.6 |
| B `.cpio` / `.cpgz` | **56 ms** / **252** | 96 | 320 |
| C `.cpio` / `.cpgz` | **159** / **764** | 289 | 985 |

- Disk writing one file's pieces in order (APFS serializes one file's writes; racing for them cost 40%) took the
  multi-block `.xz` from 400 to 277 ms, the pzstd-made `.zst` from 247 ± 43 to 189 ± 3.5 (it had tied `pzstd`; 275 ±
  40 → 197 ± 7.5 in an earlier run), and plain tars' large files (C `.tar` 204 ± 66 → 174 ± 10; a 1 GB file from a tar
  266 ± 69 → 162).
- The closest rows: B and C `.tar.zst` against `bsdtar` (1.2x), C `.tar.gz` and `.cpgz` (1.3–1.4x: deflate on one
  core, since a gzip stream has no independent units), `libdeflate-gunzip` on one gzip file (1.14x).
- Mallocs per extraction are flat in size (`CompressedFile-*`, `StreamArchive-*`, 7z's and the parallel sources'
  thresholds): tar 308 and 316, cpio 302 and 308 per extraction of 1,000 and 4,000 files; the bz2 and xz single-file
  thresholds re-taken for the parallel source (278 and 137, from 129 and 130: each decoder's state, made once).
- What step 6 added: `.Z` (LZW), `.lz4` (LZ4 frames, XXH32), Apple's framed LZ4 and LZFSE streaming; parallel decoding
  of multi-unit streams (`ParallelStreamSource`: xz blocks from the index, Zstandard frames by their headers, bzip2
  blocks by a scan for the magic at every bit, the in-order decoder for anything irregular); tar (ustar, pax with
  SCHILY and LIBARCHIVE xattrs and creation times, GNU long names) and cpio (odc, newc, crc) with AppleDouble `._`
  entries merged and hard links through Disk, matched against `bsdtar`, `bsdcpio`, and `ditto` with `diff -r` on
  corpus A; the Mac encodings; 7z. The layer: `ArchiveFormat` and `Archive` open all of them, `nunarchive` lists,
  tests, and extracts them, and the app has document types for each (imported where the system lacks them:
  Zstandard, LZMA, LZ4, LZFSE, 7z).

Left from step 6's review (29 findings, 25 fixed): a path named twice links its last state; a hard link to a symbolic
link; gzip's trailing garbage is an error; cpio `crc` sums unchecked (`LESSONS.md`, "tar and cpio"); links pointing
outside the destination are made as stored, as for every format (nothing is written through one); xz slots sized from
the index's claims (counted in the budget, uninitialized memory).

## Step 1's measurements: cancellation and the first formats against every tool (2026-11-27, M1 Max)

**Cancellation** (a driver extracting into a staging directory, cancelled after a delay; release build): stopping was
already within 100 ms everywhere, and **removing the staged tree was the whole delay**, which made the background
discard the fix (`ARCHITECTURE.md`, "The layer").

| Archive | Cancelled at | Returned in | `discard()` took |
|---|---|---|---|
| Xcode 27.3 beta 2 `.xip` | 4 s: 41,227 entries, 1.2 GB | 82.7 ms | 5,042 ms |
| the same | 9 s: 71,232 entries, 3.9 GB | 87.4 ms | 7,280 ms |
| Xcode 27.3 beta 2 `.aea` | 4 s: 53,326 entries, 1.7 GB | 81.5 ms | 4,743 ms |
| the same | 0.3 s: 139 entries | 53.1 ms | 16.0 ms |
| 1 GB entry, deflate (zip) | 0.7 s: 971 MB | 26.2 ms | 4.5 ms |
| 1 GB entry, LZMA (zip) | 0.7 s: 70 MB | 6.2 ms | 0.2 ms |

**zip and `.aar` against every tool** (`hyperfine`, 3 runs after a warm-up, mean wall, output on the same SSD;
corpora: A, the SDK's `usr` (19,734 items, 266 MB); B, six large files (text and random, 470 MB); C, one 1 GB file,
half text, half random; zip by Info-ZIP at `-6` with links, `.aar` by `aa archive`; 7-Zip with `-snld`, without which
it refuses links leading out of the destination):

| zip | A | B | C |
|---|---:|---:|---:|
| **nunzip** | **1.023 s** | **213 ms** | **779 ms** |
| `ditto -x -k` | 4.695 s | 370 ms | 1,111 ms |
| `tar` (macOS, bsdtar 3.7) | 2.436 s | 504 ms | 1,397 ms |
| `bsdtar` (Homebrew) | 2.538 s | 407 ms | 1,213 ms |
| `unar` | 3.013 s | 453 ms | 1,411 ms |
| `7zz` | 2.858 s | 845 ms | 2,583 ms |
| `ouch` | 3.169 s | 669 ms | 1,884 ms |
| `unzip` (macOS) | 3.951 s | 2,231 ms | 7,058 ms |
| `unzip` 6.0 (Homebrew) | 3.646 s | 1,989 ms | 6,263 ms |

| `.aar` | A | B | C |
|---|---:|---:|---:|
| **nunarchiver** | **1.550 s** | **84 ms** | **488 ms** (±67) |
| `aa extract` | 1.950 s | 179 ms | 519 ms |

The narrowest lead was C as `.aar` (6%, within the spread): one large file is one writer.

## 2026-12-28: limits that describe another Mac

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. On this Mac a few allocation limits, set on the M3 Ultra, are missed: `Package-gzip` 173 mallocs (limit 163), `Package-latest-12` 170 (162). The committed code (`5d5003c`) misses the same ones here, so no change of these days is behind it. They
count what the workers' timing makes of a run (how many decoders take a unit, which buffers are reused). The limits stay as they are: raising them would hide a regression on the other Mac.
