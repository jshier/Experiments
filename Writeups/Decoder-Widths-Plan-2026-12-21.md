# Decoder widths from a description of the system (2026-12-21): done

Every format starts a decoder per active core (Apple formats, `.zst`, `.lz4`, …, ZIP verification) or per
`hw.perflevel0` core (7z, RAR), whatever the format, the output, or the Mac. This plan replaces that with a
description of the system (`SystemResources`) that the Unwrap app and the `unwrap` tool pass down, from which each
format asks for the decoders and memory it can use. The range to serve is the M1 (4+4 cores, 8 GB) to the M5 Ultra,
scaling with processor, memory, and disk. Load isn't considered.

## Measurements

M3 Ultra (Mac15,14: 24 performance cores in clusters of 6, 8 efficiency cores, 256 GB), macOS 27.3, internal SSD.
Through `Archive.verify`/`extract`, widths interleaved, medians; the driver, fixtures, and TSVs are in
`~/Scratch/decoder-widths.noindex`. Decoded size 1,060 MB (Silesia ×5) unless stated. Milliseconds.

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

### What they say

1. A width isn't a property of the format: it's the ratio of **whatever consumes the decoded bytes in order** to **one
   core's decoding rate**. With nothing in order, every core helps, efficiency cores included (+3–16% speed for 6–12%
   more CPU). Yesterday's "zstd peaks at 16–24" didn't reproduce through the real client.
2. In-order stages found: LZ4's content checksum (~10.5 GB/s), one file's writes (~8.5 GB/s on this SSD), and a tree's
   writes (~8.5 GB/s of large files, 5 lanes).
3. The first is a ratio of two things a core does, so it carries across chips. The disk's isn't, and must be observed.
4. Too many decoders cost 5–25% time at worst, plus CPU and memory. Too few cost time in proportion. Estimates err high.

One core's decoding rates here (GB/s, decoded bytes over CPU time): lz4 2.4–2.8, lzbitmap 3, lzfse 1.7, zstd 1.4,
zlib 1.2, RAR5 0.3, bzip2 0.16, LZMA/xz 0.15.

### Other Macs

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

## Design

### `SystemResources` (BytesAsync)

The library every format package already depends on. Static facts, a memberwise initializer so any Mac can be described
in a test, and `.current` read once.

- `coreLevels: [CoreLevel]`, fastest first: `kind` (`.super`, `.performance`, `.efficiency`), `count`, `clusterCores`,
  `l2CacheSize`, `speed` relative to the fastest level (1; efficiency 0.4, measured here at 0.38–0.44; a second
  performance level 0.7, **assumed**).
- `memory`: physical bytes.
- `storage: Storage?`: `writeRate`, bytes a second for one stream of large writes. `nil`: not known, taken to keep up
  with a core.
- `cores`, `performanceCores` (every level but efficiency), `clusterCores`.
- `cores(matching: Double) -> Int`: how many cores, fastest first, add up to that many of the fastest.

### Decoders (BytesCompressionAsync)

`DecompressionFormat.decodingRate` (the table above) and
`SystemResources.decoders(decodingAt:into:orderedRate:)` with `DecodedOutput`:

- `.memory` (verify, list, print): all cores; with an in-order checksum, `cores(matching: 1.2 × 10.5 / rate)` = 6 for lz4.
- `.oneFile`: `cores(matching: 1.2 × 8.5 / rate)`: zstd 8, lz4 5, bzip2 and xz all.
- `.files`: twice that (small files and faster disks): zstd 15, lzfse 12, zlib 17, lz4 9, LZMA and bzip2 all.
- With a known `writeRate`, the file outputs' 8.5 becomes the lower of the two, with a margin of 2 rather than 1.2, as a
  disk's rate doesn't scale with the core (an M1's cores are slower than those the rates were measured on). At least 2.

`ParallelStreamSource.make` takes `decoders: Int?` and the resources: only it knows whether an LZ4 frame has a content
checksum. An explicit count always wins.

### Disk speed

`VolumeSlots` (Disk's per-container pool, which lives as long as the process) records large writes' bytes and time: two
clock reads per write of 1 MiB or more. Once an extraction has written 256 MiB that way its rate is a sample, and the
pool keeps **the best**: a busy disk's low sample never sticks, and an early sample flattered by the page cache only
loses the saving. An extraction whose resources have no `storage` takes the destination pool's. So the app and a
multi-archive `unwrap` learn a volume; a first extraction assumes a fast one. No probe writes.

### Memory

| | Today | Now |
|---|---|---|
| Apple and stream formats, extracting | max(1 GiB, cores × 64 MiB) | the same, at most memory / 8 (at least 512 MiB) |
| Apple and stream formats, reading | up to cores × 100 MiB, memory / 8 | the same |
| 7z, RAR decoded chunks | 768 MiB | performance cores × 32 MiB, 256 MiB to memory / 16 |
| 7z, RAR dictionaries | 1 GiB | max(1 GiB, cores × 64 MiB), at most memory / 16 |
| Admission | half the memory; estimates from core counts | the same share; estimates from the same rules |

An 8 GB M1 goes from 1.75 GiB to 768 MiB for a 7z; this machine's dictionaries go from 1 to 2 GiB. A stream needing
more than the whole budget is still decoded alone.

### Passing it down

`ArchiveOptions(resources: = .current)` and `ContentOptions(resources: = .current)` carry it to `ExtractionSettings`,
`AEAReadOptions`, `SevenZipExtractionOptions`, `RarExtractionOptions`, and ZIP verification, whose own initializers take
it too. The app's expander and inspector and the tool's commands read it once and pass it. `AEAReadOptions.decodeThreads`
becomes optional (`nil`: the format's choice). `--decoders`, `--writers`, and the rest still win. 7z, RAR, and ZIP ask for
all cores (their methods are slow, or have nothing in order); writers stay one per performance core.

## Tests

- `SystemResources` for an M1, M4 Max, M5, M5 Pro, M5 Max, this Mac, a guessed M5 Ultra, one core, and no levels.
- A table of decoders by format and output for those, monotonic in cores, never 0 or over the cores.
- Memory budgets at 8, 16, 64, and 256 GB. Explicit counts win at every layer.
- The LZ4 source starts the policy's count only with a content checksum (`decodersStarted`).
- Write-rate samples: too few bytes give none, the best stays, an explicit `storage` wins.
- Existing suites; output compared with the baseline driver's.

## Risks

- Only the M3 Ultra is measured. The 0.7 for M5 performance cores and every other Mac's result are predictions; the
  driver is kept so they can be checked.
- `ParallelCiphers.defaultLanes` also reads `perflevel0` alone (6 lanes on an M5 Max). It cuts messages into equal
  chunks, so slower cores may not help: left, noted.
- An archive on a slow disk being *read* isn't modelled: waiting decoders cost little.

## Review (2026-12-21) and amendments

A separate reviewer read the plan and the code and probed write rates. These replace the text above where they differ.

1. **Disk speed is the container's, over the time any large write is in flight.** Summed per call it was 1.5–1.8 GB/s for
   five files at once on a disk doing 7.4–8.5. The latest sample counts, over 1 GiB rather than 256 MiB (a fresh disk
   image took 256 MiB at 2.85 GB/s and 1 GiB at 1.73), not the best.
2. **A known rate only lowers a count**: `min(for an unknown disk, 2 × rate / decoding rate)`. As written, learning that
   a disk was fast raised zstd from 8 to 13. It saves CPU, not time: on a 1 GB/s volume every count took as long.
3. **The tool's `--writers`, `--file-system-width`, and `--pass-width` become optional**: they always overwrote the
   description's.
4. **Counts are resolved where a source is made**, from the format and the output, so the look-ahead (a multiple of the
   decoders) follows. Only the LZ4 cap goes to `ParallelStreamSource.make`. Authentication and decrypting to a file (its
   decoders write) take every core.
5. **Memory floors win** where a share of a small memory is below them: 512 MiB for the Apple and stream formats, 256 MiB
   each for 7z's and RAR's chunks and dictionaries.
6. **One core gets one decoder**: "at least 2" is gone.
7. **Disk's defaults** follow every performance level (writers / lanes / pass width): M1 4 / 2 / 4, M5 4 / 2 / 4, M5 Pro
   18 / 4 / 6, M5 Max 18 / 4 / 6, M3 Ultra 24 / 5 / 6 (unchanged). The per-container pools are the process's: always
   this machine's.
8. Not taken: merging `ArchiveOptions.decoders` with `read.decodeThreads` (a separate cleanup), and admission's flat
   estimate for compressed streams (raising it would run fewer small archives together on an 8 GB Mac).

More measurements, for what the review found missing (extraction, ms):

| Input | 6 | 8 | 12 | 16 | 24 | 32 | |
|---|---|---|---|---|---|---|---|
| Xcode 27.3 RC `.xip` | 11,247 | | 10,061 | 9,849 | 10,007 | 9,774 | one run each; an earlier 12,240 at 32 didn't repeat |
| RAR5, 28 volumes | | 361 | | 404 | 405 | 392 | 8 runs from 16 |
| 7z LZMA | | 843 | | 560 | 487 | 474 | 8 runs from 16 |
| ZIP, Silesia ×5, by writers | | 148 | | 141 | 138 | 133 | within the noise: ZIP's writers stay as they are |

Corrections: ZIP verification and archives of a few large blocks don't gain from efficiency cores (their largest item, or
their count, decides). Extracting 7z at 32 rather than 24 gains 3% for about a third more memory, which its budgets bound.

## Built (2026-12-21)

As designed and amended, with these changes from measuring and from a review of the code:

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

Old defaults against new (ms, medians of two alternated turns; `Fixtures/DecoderWidths`; more in
`NativeArchives/RESULTS.md`): the times are the old ones or better everywhere, the gain is in processor time and memory for
the fast formats, and in time for verifying 7z (−5%) and RAR (−15%).

Not measured: any other Mac. `swift run -c release decoder-widths --width default 4 8 … -- ARCHIVES` (from
`NativeArchives`) shows whether its choice is near the best there.
