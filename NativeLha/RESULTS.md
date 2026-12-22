# NativeLha results

How it's built: `ARCHITECTURE.md`. The codecs memory to memory: `BytesCompression/RESULTS.md`, "2026-12-22: LHA". The archives:
`lha-samples` (lhasa's 233 test archives) and `lha-large` (LHa for UNIX 1.14i-ac's: Silesia's dickens, xml, samba, and mozilla as
`-lh5-` and `-lh7-`, 88.4 MB; dickens and xml as `-lh1-`, 15.5 MB; 2,000 files, 8.9 MB, as `-lh5-`).

## 2026-12-22: cold archives (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (Disk's shared read-ahead, `Disk/RESULTS.md`, same date; "before" had `PayloadPump`'s windows of `MADV_WILLNEED`, added the same day, −33% then):
`silesia-lh5.lzh` 85 → 80 cold, 77 → 78 warm (test: 85 → 78, 80 → 80); `small-lh5.lzh` 55 → 56 cold, 54 → 55 warm.

## 2026-12-22: verification through `checkEach` (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

BytesAsync's shared loop, whose one-worker form makes no array and no closures: `Verify-200` and `-2000` 4 mallocs → 1 (limits
lowered). On every core 2,000 `-lh5-` files take 2.7 ms and 23.3 ms of CPU, against 22.5 ms on one worker: nothing shared is
fought over. `unwrap test --decoders` is honoured (it used every core whatever it was given).

## 2026-12-22: the package (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 12–54 from other agents)

**Against the tools** (`Tools/compare-runs`, whole processes, interleaved, 3 rounds, minimums; times under load, counts don't mind it).
`ours` is a driver of a few lines with a set number of workers, `unwrap` the shipped command. No other tool uses more than one core.

| Test (decode, check CRCs) | lh5, 88.4 MB | lh7, 88.4 MB | 2,000 files |
|---|---|---|---|
| **unwrap** | **0.08 s, 1.01 G** instructions | | **0.01 s, 279 M** |
| **ours, one worker** | **0.12 s, 989 M** | **0.10 s, 865 M** | **0.03 s, 253 M** |
| bsdtar (libarchive, `-xOf`) | 0.43 s, 2.26 G | 0.39 s, 2.04 G | 0.07 s, 425 M |
| 7zz (`-mmt1` or not) | 0.48 s, 2.75 G | 0.45 s, 2.54 G | 0.08 s, 628 M |
| unar (`lsar -t`) | 0.72 s, 9.36 G | | 0.15 s, 2.05 G |
| lha (lhasa 0.6.0) | 1.11 s, 14.8 G | 1.01 s, 13.3 G | 0.15 s, 1.92 G |

| Extract | lh5, 88.4 MB | 2,000 files |
|---|---|---|
| **unwrap** | **0.08 s, 1.09 G** | **0.05 s, 2.04 G** |
| **ours, one writer** | **0.12 s, 1.06 G** | **0.16 s, 1.88 G** |
| bsdtar | 0.43 s, 2.30 G | 0.22 s, 2.48 G |
| 7zz | 0.50 s, 2.89 G | 0.22 s, 2.28 G |
| unar | 0.72 s, 9.43 G | 0.32 s, 4.00 G |
| lha | 1.27 s, 16.8 G | 0.33 s, 4.33 G |

`-lh1-` (15.5 MB), which 7zz and bsdtar don't decode: one worker 0.08 s and 601 M instructions, lha 0.24 s and 2.81 G, lsar 0.27 s and 3.20 G.

**Where counts say we don't win: listing.** `unwrap list` of 2,020 entries takes 95.9 M instructions and `lha l` 85.4 M; of one entry, 74.4 M and
29.4 M. An entry costs 11 K against lha's 28 K; what's left is starting a 17.6 MB Swift program, the same for every format. All are at or
under 10 ms, `time`'s resolution. 7zz (347 M), lsar (611 M), and bsdtar (119 M) are behind.

**Allocations and system calls** (`Thresholds/`; the benchmark's archives of 5-byte stored files): opening makes 4 mallocs for 200 entries and for
2,000; verifying with one worker 4 and 4; extracting with one writer 60 and 64, with 884 and 8,544 system calls (4.3 a file).
Peak memory: 5 MiB with one writer.

**Correctness.** 209 of lhasa's 233 archives extract to what lhasa extracts, item by item: contents' CRC-32, modes where the archive has
them, dates, links (`CorpusTests.everyArchive`; manifests made by `lha` under UTC). The other 24 are listed there with the reason: 11 hold only
methods without a decoder (`-pm1-`, `-pm2-`, `-lh2-`, `-lh3-`), 3 are Mac files at level 0, one is 4 GiB (bulk), and 9 are hostile, cut, or
unnamed entries, or OS/2's attribute files, where lhasa stops or does otherwise. The bulk tests add that file and LHa for UNIX's archives.

**Resource forks have no real sample.** No MacLHA archive found has one: all of lhasa's hold empty resource forks. The two layouts read (the data
fork padded to 128 bytes before the resource fork, as MacBinary says, or not, as lhasa's size check has it) are tested with archives made here.
A file whose sizes fit both is written as it is.
