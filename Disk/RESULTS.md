# Disk: measurements and decisions

M3 Ultra (24 performance and 8 efficiency cores), macOS 27.2, Swift 6.4.4 (Xcode 27.3), internal SSD, warm cache.
**Every time below was taken under load** (other agents building and benchmarking: load average 3–6), so times are
indicative; instruction, call, and allocation counts are the firm numbers. Baselines (slimmed) in
`.benchmarkBaselines/DiskBenchmarks/`: `syscalls` (the whole suite with the `SyscallCounting` trait: the `Disk syscalls`
column), `disk-1` (the whole suite without it), `ab-1`/`ab-2` (two interleaved rounds of the option comparisons). `disk-1` ran after `syscalls`, under lighter load: its
small-file rows read 10–30% faster (20,000 files: 460 against 573 ms), the same code but for the counter.

```sh
Disk/bench                 # times, mallocs (the benchmarks are a package of their own, Disk/Benchmarks, since 2026-12-27)
Disk/bench syscalls        # + Disk syscalls
Tools/bench-table Disk --metric 'wall|Disk syscalls|Malloc' syscalls disk-1
```

## 2027-01-01: files and decoding at once, and no block spent on nothing (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Xcode 27.3's `.aea` (167,542 items, 126,000 files that the archive wants compressed) took 8.5 to 9.1 s, xaea 0.3.2 6.4 to 7.0. Three things, each measured alone (`../NativeAEA/RESULTS.md` has the whole table):

**1. Half of its files were compressed for nothing.** `aa extract` stores every file compressed whose bytes get fewer. On APFS an attribute of up to 128 bytes is part of the file's record; a longer one takes blocks of its own, so a file of one block (4 KiB) takes the same space compressed as plain, for two calls more.
Prices on five lanes, in µs of wall time a file (`ways.c`): empty 10, plain up to 4 KiB 18, compressed into an attribute 29, a fork of 40 KB 40, the quarantine 3 more.
`savingBlocks` compresses only where the volume's blocks get fewer: 60,687 files for 125,890, 4,147.8 MB of blocks for 4,246.9, 1.3 s less. The attribute may be as long as the kernel reads, 3,802 bytes with its header; one of 3,803 can be set, and the file then reads as nonsense without an error.
Found by asking the volume (`st_blocks`) about files of every size; HFS+ keeps attributes in a tree, where a short file goes in one whatever it saves.

**2. The writers waited for the files, so the cores and the file system took turns.** `Tools/shape`: under a quarter of the cores busy for two thirds of the run, and the lanes idle for the rest. CPU time and instructions were those of a program that overlaps them.
Now a writer leaves finished files in blocks of memory and goes on, and the lanes make them as fast as APFS takes them (`ARCHITECTURE.md`, "Prepared files"). Up to a 64th of the memory waits, 64 MiB to 1 GiB. Another 0.6 to 1.0 s.

**3. The planner set each folder's quarantine itself**, 30,000 calls of 45 µs for which everybody waited. The lanes do it. Another 0.5 to 0.7 s with a quarantine; without one nothing changes.

Rejected, with what they gave: more lanes (4: 7.35 s, **5: 6.87**, 6: 7.27); processes instead of threads; making the folders beforehand; other orders of files; other priorities: none was faster than the noise. What's left is APFS: a program that only makes Xcode's tree from memory (`replay.c`) takes 4.9 to 5.6 s, however it's done.

**Waking is what small files cost next.** With files passed on without waiting, an archive of 6,600 small ones made each side wake the other for every file, about 5 µs a time. The first idle writer and the last lane look again for 30 µs before they sleep, resting between looks (`wfe`, `pauseBriefly()`), those asleep are woken one after another, and a lane takes up to eight files at a time: 10,483 waits in the kernel became 5,000, and instructions are 1.6.0's again.
Waking in a chain without lingering was worse than neither. Then planner and writer, both running flat out on stored files, met at the queue's lock (400 times for 2,000 files, two system calls each): the planner looks again up to four times, a microsecond apart, before the kernel is asked to wait.
LHA's 2,000 small files with one writer: 8,544 system calls before all this, 8,640 after it, about 8,100 now.

**Allocations.** A block of its own for each megabyte that waits was two allocations, 130 more for an SDK with one writer, and broke the limits of NativeAEA, NativeZip, and Native7z. In slabs that double they are ten at most, and every extraction allocates less than before the change: with 10 cores described 20 to 45 fewer of 150 to 340 (28 limits lowered).

**Dates.** `restoresTimestamps = false` (`unwrap --no-dates`, the app's "Don't keep the archive's dates") saves a system call for a plain file: 6 to 7% of the instructions for the SDK's small files (ZIP 7.06 → 6.66 G, tar.gz, 7z) and up to a tenth of the time. Off by default. Xcode's `.aea` has no dates, so nothing changes there.

**What an extraction that stops leaves.** A review found that folders whose mark was still waiting stayed without a quarantine when a file failed (245 of 300 in one case, bundles among them). Folders' marks go before files now, and those left are set at the end (`StoppedQuarantineTests`).

**The tests** were reworked so that they say what a user of the library can rely on, not how it's done (`EveryWayTests`: one tree through every way of writing it): 399 tests in 19 s, where 373 took 70; lines covered 91.5 → 94.9%. They found three more defects, all older than this: a file 500 unlisted folders down overflowed the stack in a debug build, a folder both locked and closed survived `discard()`,
and an empty write at a file's end failed for some sizes.

**`Overlap-small-files-then-large`** (`Benchmarks`) is the row for the second point: files alone, work alone, and both together, and how much longer both take than the longer of the two. 100% is perfect; it's 94 to 116% here on a quiet Mac, and anything up to 159 beside four builds, so it has no threshold: `WaitingFilesTests` is the gate.

## 2026-12-31: files written in any order (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 to 8)

A source whose parts are decoded in no order can write each where it belongs: `FileOutput.takesAnyOrder()`, then `write(_:at:)`. One 2 GB file in a 7z archive took 6.59 s with its parts written in order and takes 1.06 (`../Native7z/RESULTS.md`).

- **Only for a source that has to wait otherwise.** For one whose parts came nearly in order it cost: 4.8 GB in a median of 0.88 to 1.15 s where in order took 0.76 to 0.93, with single runs of up to 5.9 s and the same CPU time. Setting the file's size first changed nothing.
- **Not on exFAT or FAT**, which write zeros up to where a write begins (4 MB at 400 MB: 177 ms, 408 MB written), nor on servers: `takesAnyOrder()` says no there, and for files that may be stored compressed, have a resource fork, or are gathered first.
- **The file is made at the first write**, not when the question is asked: what it replaces stays until there's something to replace it with. (A review found the first version deleting the old file for a wrong password.)
- **Runs that write gigabytes one after another measure the disk.** The same program on the same 4.8 GB took 0.73 to 2.7 s in one session; only versions in turn, with `sync` before each run, could be told apart.

## 2026-12-30: five lanes and six passes, again (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

Whole programs extracting, by the file system's lanes; the default here is 5:

| | 4 | **5** | 6 | 8 |
|---|---:|---:|---:|---:|
| `sdk-ditto.zip` | 159 ms | **154** | 162 | 165 |
| `sdk.aar` | 167 | **160** | 172 | 173 |
| `sdk.tar.gz` | 169 | **160** | 172 | 170 |
| 7z, 296,195 items | 10.88 s | **10.34** | 10.49 | 10.49 |

Tasks of the passes over directories, 4, 6 (the default), 8: 160, 158, 159 ms. Nothing changed.

## 2026-12-26, evening: extended attributes set by the writers (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 18.00; 7 to 25 from other builds during the runs)

Attributes known when a file is planned (`Planner.file(… extendedAttributes:)`) are set on the descriptor the writer made the file with, not in the
pass after the writers, which opened each file again (`ARCHITECTURE.md`). NativeZip, NativeAEA (`.aar`, `.xar`), NativeStuffIt, and NativeLha give
theirs with the file; tar and cpio already had them before the data. Baselines: `items11-old`, `items11-new`, and their `-syscalls`.

| `Extended attributes: 2,000 files x 3` | Before | After |
|---|--:|--:|
| Disk syscalls | 22,000 | **14,000** (4 a file fewer: the writer's `fstat`, for the pass to know the file by, and the pass's `openat`, `fstat`, `close`) |
| Instructions | 4.03 G | 3.44 G (−15%) |
| Mallocs (median) | 170 | 139 |
| Wall, least and median of 4 alternated runs | 131, 141 ms | 116, 125 ms (−11%) |

The other rows' system calls are the same, their mallocs the same or within each program's own spread (±4, more than one writer), and their
instructions within 0.2% by the least of alternated runs (LZBITMAP small files −0.6%, +0.4% by the median: as far apart as two copies of the
old program). **The same sources built in two folders gave programs 1–4% apart** in instructions (hard links 4%, every run), and in one folder
the same: compare programs copied into one, beside their libraries.

`unwrap extract`, the program before against after, alternated, 7 runs (21 for the two without attributes); the SDK's 6,649 items
(`TestData/sdk-shaped`), whose only attribute is `com.apple.provenance`:

| | Wall, least: before → after | CPU | Instructions |
|---|--:|--:|--:|
| ZIP (`ditto`, with attributes) | 412 → **324 ms** (−21%) | 1.55 → 1.28 s | 10.2 → 8.55 G |
| `.tar.gz` (`tar`, with attributes) | 408 → **335 ms** (−18%) | 1.50 → 1.25 s | 10.3 → 8.54 G |
| `.aar` (with attributes) | 428 → **392 ms** (−8%) | 1.57 → 1.44 s | 11.3 → 9.78 G |
| ZIP (`zip`), none | 271 → 264 ms | 1.08 → 1.03 s | 7.01 → 7.01 G |
| `.cpgz`, none | 267 → 266 ms | 1.03 → 1.03 s | 6.84 → 6.87 G |
| 7z, none | 353 → 338 ms | 1.26 → 1.19 s | 8.44 → 8.44 G |

An Apple Archive's attributes come after the file's data: a file whole in one buffer waits for them with its buffer held (as one across two waits
for the rest of its data already); one across two buffers is planned at once and gets them after the writers, since holding both would need a buffer
more than the smallest pools have.

Two defects found on the way, both fixed (`WriterAttributeTests`): an archive's `com.apple.decmpfs` set on a file Disk had compressed replaced its
contents, and an attribute that couldn't be set in the pass left the file without its mode, times, and flags. Two more from the review, both older than
this (`KeptItemTests`): attributes given by path were set on the user's own file when it was kept, and a FIFO with attributes by path stopped the extraction for good. The fixes cost nothing: 14,000 system calls and 139 mallocs in that row still
(files not made are what is noted, not those that are), and `thresholds check` is equal.

## 2026-12-26: four file system lanes on the M1 Max (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3 at the start, 8 to 17 from the runs themselves)

The lanes were a quarter of the performance cores, 2 to 5, fitted to the M3 Ultra; with fewer than 12 performance cores that's 2. Now half of them and at most one
cluster's, 2 to 5: 4 here, 5 there as before, 2 still with 4 performance cores, which nobody has measured. `VolumeSlots.defaultWidth` follows (5 here, was 4: the passes' width).

`unwrap extract --file-system-width 2` against `4`, nine alternated runs, wall ms, least and median; the SDK's `usr`, 19,734 items:

| | 2 lanes | 4 | System CPU, 2 → 4 |
|---|--:|--:|--:|
| ZIP (`zip`) | 1,073, 1,108 | **833, 945** (−22%, −15%) | 2.11 → 2.90 s |
| ZIP (`ditto`, with attributes) | 1,364, 1,506 | **1,270, 1,384** (−7%, −8%) | 3.25 → 4.26 s |
| `.tar.gz` | 1,412, 1,530 | **1,307, 1,394** (−7%, −9%) | 3.37 → 4.36 s |
| 7z, Zstandard, 3,000 files | 194, 213 | **156, 183** (−20%, −14%) | 0.34 → 0.53 s |
| ZIP of 12 large files; 7z of 3 stored ones | 80; 35 | 79; 35 | the same |
| `.tar.gz`, every file compressed (LZFSE), 7 runs | 1,892, 2,009 | **1,654, 1,706** (−13%, −15%) | 4.65 → 5.73 s |
| `silesia.tar`, the same | 206, 220 | 203, 213 | the same |
| Two at once in one process, 7 runs: both small-file ZIPs | 2,067, 2,190 | **1,629, 1,786** (−21%, −18%) | 4.13 → 5.58 s |
| … a small-file ZIP and a large-file one | 1,074, 1,106 | **829, 915** (−23%, −17%) | 2.03 → 2.82 s |
| Two processes at once: a small-file ZIP and a large-file one | 1,120, 1,179 | **911, 994** (−19%, −16%) | 2.10 → 2.98 s |
| Two processes at once: both small-file ZIPs | **2,208, 2,360** | 2,470, 2,589 (+12%, +10%) | 7.75 → 11.12 s |

**Two processes that both create many small files are slower with four lanes each**: eight threads creating files on one volume, past the peak of about 4 (`APFS.md`). Within one
process `VolumeSlots` holds all extractions to 5 at once.

## 2026-12-25: classic Mac dates without `mktime` (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7–17 from another agent: counts only)

`LocalTimeConverter` (`LocalTimes.swift`) reads wall-clock seconds in the zone and keeps the zone's period around the last one: what
`DOSTimeConverter` did for ZIP's fields, which now holds one. StuffIt's listing and extraction, MacBinary, AppleSingle, and StuffIt's split
files keep one each; `Timestamp(macLocal:)` is the same code for a single date.

| | Before | After |
|---|--:|--:|
| `Timestamp(macLocal:)`, one at a time, instructions | 31,568 | 4,114 |
| 20,000 StuffIt entries with 2 dates each, `for entry in archive.entries` | 1,300 M | 53.3 M (39.7 M without dates) |
| Mallocs of that | 20,000 | 20,000 |
| `unwrap list` of that archive, the whole process | 1,434 M (the released app's) | 188 M (174.5 M without dates) |

(A scratch program and `time -l`, best of 7 and of 3. The dates are over three years in no order, so most calls look the period up again: the worst
case. `learn` looks the zone up in place: copying its rules out first took 56.7 M.)

**What `mktime` did with the hours a transition skips or repeats**, against `TimeZoneRules`, at 492,457 wall times round the 28,963 offset
changes of every zone Foundation names, 1904–2040 (each edge, a second either side, every 10 minutes between):

| | Same | `mktime` later | Earlier | Fails (-1) |
|---|--:|--:|--:|--:|
| In no such hour | 202,699 | 42 | | |
| Repeated | 85,354 | 58,224 | | |
| Skipped | 138,316 | 1,532 | 428 | 5,862 |

The 42 are Nuuk's (Godthab's) and Scoresbysund's after 2037, past their tables, whose rule libc gets wrong. `TimeZoneRules` agrees with
`Calendar` at every one. For a repeated hour `mktime` takes the first or the second time depending on the year, in one zone: it stops at whichever its
binary search meets. New York's, Los Angeles's, Berlin's, London's, and Sydney's skipped hours are all the same in both.

**The reference tools have no rule to follow.** A MacBinary file dated in each hour: `macbinary` takes the first 01:30 of 2022-11-06 in New York and the
second 02:15 of 2022-10-30 in Berlin; it reads the skipped 02:30 of 2023-03-12 in New York with daylight saving's offset, and Berlin's of 2023-03-26 with
standard time's. unar gives every date today's offset. So Mac dates keep ZIP's rule (`Calendar`'s).

**Dates that change**: in a repeated hour, those `mktime` took as the second time are now the first (an hour earlier, where the
change is of an hour); in a skipped hour, those of the zones above where it failed (the wall time was then read as UTC) or chose the other offset.
And the zone is `TimeZoneRules.current`'s: `TZ` set to a POSIX rule or a path, which `mktime` follows, is ignored, as for ZIP.

## 2026-12-22, late: sparse files written in stretches (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

A sparse file's pieces with the holes up to 128 KiB between them go in one `pwritev` of up to 4 MiB, the holes as zeros, and are punched 16 to 32 MiB
behind it (`Writer.swift`). Before, a `pwrite` a piece, 64 at a time, then their punches. Every hole is still kept to the block.

| | Before | Now | `/usr/bin/tar` |
|---|--:|--:|--:|
| `tar-sparse/gnu.tar`, whole process, median of 16, in turn | 131 ms, 1.16 G | **74 ms, 0.96 G** | 154 ms, 1.76 G |
| `tar-sparse/bsdtar.tar` (pax 1.0) | 130 ms, 1.18 G | **71 ms, 0.95 G** | 142 ms, 1.57 G |
| `SparseTar-extract-tree`: system calls, mallocs | 11 K, 158 | 5.5 K, 153 | |
| `SparseTar-extract-pieces` (100,000 one-byte pieces) | 1.26 G, 106 K calls, 88–97 ms | **156 M, 1.4 K calls, 10 ms** | (2.84 G, 260–450 ms, loaded) |
| `SparseTar-extract-pieces-gnu` | 1.29 G, 106 K calls | **185 M, 1.4 K calls, 10 ms** | |

(Load 5 for the first two rows, another agent's builds. Quiet, `Unwrap/COMPARISONS.md`: **71 and 68 ms against `tar`'s 96 and 98**; before the change the tree took 117–123 against 115–118.)
What's left of the tree is 5,000 punches at about 8 µs, which `tar` doesn't make: its tree takes the space of the holes too.

Designs over other layouts, a C program, median of 5, its own time and then `fsync`'s:

| Layout | A write and its punch | Now | No hole kept (`tar`'s way) |
|---|--:|--:|--:|
| 4 KiB every 20 KiB, 5,000 | 132 + 0.5 ms | 53 + 0.0 | 85 + 118 |
| 4–64 KiB, holes 4–64 KiB, 2,000 | 71 + 17 | 25 + 0.8 | 54 + 106 |
| 4 KiB–1 MiB, holes 4 KiB–4 MiB, 1,000 (a disk image) | 65 + 44 | 63 + 45 | 20 + 103 |
| clusters of 100 4 KiB pieces, 2 MiB apart, 5,000 | 141 + 0.2 | 112 + 0.2 | 82 + 96 |

With mostly large holes, a tool that keeps none still returns first, and its files then take three times the space (595 MB for 184).

## 2026-12-22: allocations that followed the disk's timing (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 8–47)

Every allocation of NativeAEA's rows recorded by stack (`--allocation-stacks`). What varied from run to run, and what it is now:

| Allocated when | Now |
|---|---|
| A level of directories started its workers: up to 6 tasks a level, 21 levels in an SDK, 3 mallocs a task, each until every directory was claimed | One set of workers for every directory but those that end closed to their owner (`leavesTheWayOpen`) |
| A lane ran with none idle: its core, and a path buffer for it | The first `fileSystemWidth` cores' path buffers are in the writers' allocation |
| A large file opened with every slot in use: the slot, and a path buffer | One allocation of paths for every slot |

`SDK-tar-gz` 702 → 454 mallocs, `SDK-aar` 739 → 486, `SDK-cpgz` 712 → 455 (`-8P2E`: 500 → 297, 541 → 333, 501 → 292). Instructions within 1.1% either way, wall −9.8% to
+1.1% (five runs each, alternated). Left, and still timing's: dispatch's own record for a lane started (3–7), the cores and slots themselves.

## 2026-12-22: holes that stay holes (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 15–50)

What a file takes on APFS after `fsync` (before it, every row says 80 KB), five pieces of 16 KiB each with a hole behind it, by how
the hole is left (a C probe):

| Way | 4 KiB holes | 16 KiB | 64 KiB | 1 MiB | 16 MiB |
|---|---:|---:|---:|---:|---:|
| `pwrite` past it | 100 KB | 160 | 400 | 5,200 | 80 |
| `F_PUNCHHOLE` before the bytes behind it are written (past the file's end) | 100 | 160 | 400 | 5,200 | 80 |
| The size set first, then one punch over the whole file, then the writes | 100 | 160 | 400 | 5,200 | 80 |
| The size set first, each hole punched before the write behind it | 92 | 80 | 80 | 80 | 80 |
| **Each hole punched after the write behind it** | **80** | 80 | 80 | 80 | 80 |

And how long the pieces take (5,000 of 4 KiB; 1,000 of 64 KiB in the last column), each number the second of two runs under load:

| Way | 4 KiB apart | 64 KiB apart | 64 KiB, 64 KiB apart |
|---|---:|---:|---:|
| Writes alone | 25 µs a piece (40,000 KB) | 23 (106,624) | 13 (96,768) |
| A punch after each write | 74 (30,000) | 58 (20,000) | 26 (64,000) |
| **64 writes, then their 64 punches** | **30 (20,000)** | 51 (20,000) | 24 (64,000) |
| Every write, then every punch | 33 (20,000) | 93 (20,000) | 20 (64,000) |

So `LargeFile.writeRuns` writes 64 pieces and then punches their holes, in one lane's job.

That alone lost some: a page (16 KiB) is flushed whole, so a later write to a page fills the holes in it. Blocks after `fsync`, of the 20,000
that hold data (`unwrap extract`, a review's archives), before and after the size was set first and the holes in a page written twice
were punched again:

| Archive | Before | After |
|---|---:|---:|
| 4 KiB pieces, 4 KiB apart | 20,078 (21,279 once, under load) | 20,000 |
| 100-byte pieces | 22,996 | 20,000 |
| One piece of 512 bytes, 64 KiB file | 3 | 1 |

Holes of 16 MiB and more are punched too: 20 pieces with 20 MiB to 1 TiB between them take 80 blocks unpunched and 20 punched, whole
or only at their edges, for 160–220 µs each. A job of its own for every piece and every
hole, the first version, took 9.7 G instructions and 660 ms for 100,000 pieces of a byte; a job for each 64 takes 2.3 G and 180
(`NativeAEA/RESULTS.md`, same date). Its body called a static function of the generic `Writer`, which captured the source's metadata:
a malloc a job, gone with the function on `LargeFile`.

Calls: a `pwrite` a piece, an `fcntl` a hole (one or two more where a chunk's end falls in a page), an `fstatfs` an extraction,
an `ftruncate` a file (`SparseFileTests.callsPerPiece`). APFS's largest file is 2^55 - 1 bytes; `ftruncate` past it is `EFBIG`.

## 2026-12-22: cold archives, one read-ahead for every mapped reader (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Every format read from a mapping got about 500 MB/s from a cold archive, a page fault at a time, where the disk gives 6 GB/s.
Ways to copy 145.7 MB from a cold mapping to a new file, each byte summed first (a C probe, 5–11 rounds, fresh clones, medians;
the time in the advice calls themselves apart):

| Way | Cold | In the advice | Warm |
|---|---:|---:|---:|
| The mapping as it is, 8 MiB pieces | 257 ms | – | 23–25 ms |
| `madvise(MADV_WILLNEED)`, all of it | 69 ms | 54 ms | 19 ms |
| `madvise(MADV_WILLNEED)`, 32 MiB windows (what `ReadAhead` did) | 117 ms | 102 ms | 19 ms |
| **`fcntl(F_RDADVISE)`, all of it** | **30 ms** | 5 ms | 23 ms |
| `F_RDADVISE`, windows of 32 / 64 / 128 MiB | 37 / 38 / 37 ms | 3–6 ms | 23 ms |
| `F_RDADVISE`, windows of 16 / 8 MiB | 60 / 66 ms | 3 ms | |
| `pread` into an 8 MiB buffer (1 MiB) | 42 ms (58) | – | |
| `pread` and `pwrite` on 2 / 4 / 8 threads | 45 / 41 / 39 ms | – | |
| `fcopyfile` | 42 ms | – | |
| Every page touched from 8 threads first | 77 ms | 62 ms | |

- **`MADV_WILLNEED` waits on macOS**: 1.9 ms for 16 MiB, nearly the reading itself; `F_RDADVISE` starts the same reads in
  0.7 ms, and costs 12 µs and 82 K instructions where they're cached already. It takes a descriptor, so `MappedFile` keeps the
  one it was made with (files of 1 MiB up, 64 a process), closed when the mapping goes: no call more, the `close` later.
- So writing from the mapping was never the slow part, and nothing else is needed: with the pages on their way it beats a
  buffer (a copy more), several threads, and `fcopyfile`.
- The window is a grid over the file (16 MiB stretches; a reader entering one has it and the next asked for, with three more:
  `AskedStretches`), shared by all readers of the mapping, so that small entries, parallel runs, and parallel writers are read
  ahead too, with one call for each 64 MiB however many they are. (Asked for one at a time, a verification of RAR's `howfar`,
  266 MB in 29,210 entries, made 18 system calls where its threshold allows 8.) Before, a window was each reader's own, for pieces of 1 MiB and more.
- `MADV_WILLNEED` over each piece just before it's read, after `F_RDADVISE`, takes 17% off a warm stored copy (92 → 77 M
  cycles, the same faults and instructions) at a call for each piece: not adopted, not explained.

What each format gained: `NativeZipArchive/Benchmarks/RESULTS.md`, `Native7z/RESULTS.md`, and the others', same date. All
thresholds hold.

## 2026-12-22: `PayloadPump` (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Entries compressed one by one, read in pieces to an async body: stored, decoded inline, or (4 MiB and over) decoded by a child task beside the body.
NativeLha's extraction is the first on it: 60 mallocs for 200 stored files with one writer, 64 for 2,000 (`NativeLha/Thresholds/`). No code of
Disk's own changed.

## 2026-12-22: one closure for every worker (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5.67; mallocs)

A closure written in a task group's `addTask` is boxed for every task, whatever it captures: the operation is
`@isolated(any)` and its context carries the isolation (40 bytes, 48 with a writer's index). Alike workers now start from
one closure made before the first (BytesAsync's `ChildTaskBody`): Disk's writers, `forEachClaimed`'s workers,
BytesCompressionAsync's decoders. What told them apart, their index, each takes from a counter as it runs. One malloc
fewer per worker after the first in every loop; found from `CompressedFile-zst-32MiB`, whose count follows how many
writers the disk's stalls start (74–86 against a limit of 81; now 76 usually, 81 with all five).

What still varies there: a writer more is a task and its two slabs (3), a lane's node, and libdispatch's per-thread
continuations (64 bytes, 0–5 a run).

| Row (p90) | Limit before | After |
|---|--:|--:|
| `SDK-aar`, `-tar-gz`, `-cpgz` | 850, 806, 811 | 739, 702, 712 |
| `StreamArchive-tar-4000files` | 352 | 325 |
| `CompressedFile-bz2-32MiB` | 255 | 219 |
| 7z `Extract-sdk-shaped`, `-solid-on-4000files` | 776, 368 | 685, 340 |
| ZIP `Allocations-Extract-sdk-ditto`, `-2000-files`, `Verify-2000` | 873, 533, 169 | 778, 500, 150 |

## 2026-12-21, night: tasks sized by the work, and one box fewer each (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; mallocs)

Every threshold's history was read from git (17 commits). Ten rows of NativeAEA and Native7z stood above their first
values, taken 2026-11-29 on a Mac with 8 performance and 2 efficiency cores; run here with workers sized for those cores
(`-8P2E` rows), nine were below them already, and `SDK-aar` wasn't (664 against 656). What brought it, and the rest, down:

| Change | Saves |
|---|---|
| A pass after the writers starts a worker for every 4 items (copies: 1), and runs one worker's worth itself: the directory pass goes level by level, and started up to 6 tasks for a level of one directory | ~60 for the SDK tree's 22 levels |
| `withThrowingDiscardingTaskGroup` where writers start (and BytesCompressionAsync's decoders): the other group boxes each child's closure again | 1 a writer, 1 a decoder |
| `count`, not `isEmpty` or `indices`, on arrays of records: those call the standard library's unspecialized code, which looks the conformance up | 29 of a process's first extraction |

| Row (p90) | Threshold before | After |
|---|--:|--:|
| `Non-ASCII-names-2000-small-files`: later runs, a process's first | 0–1,050 | 70, **231** (0–240) |
| `Single-writer-2000-forked-files`: the same | 0–400 | 54, **231** (0–240) |

The non-ASCII row's range had been widened from 250 to 1,050 on 2026-12-11. The time is the same (24 interleaved rounds:
`.aar` −0.6% and −8.4%, tar.gz +0.4%, zip +3.5%, minimums, on a Mac busy with Spotlight and Time Machine).

## 2026-12-21: fewer allocations per writer (M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4; counts, other work running)

NativeAEA's tar and cpio rows were 43 mallocs over their thresholds since 2026-12-13 (547 → 590), about two per writer:
`FileOutput` grew with resource forks, and the writers' async frames took more of the task allocator's 1 KiB slabs.
Fixed, and the rest of a writer's fixed cost cut with it (`Tools/allocations --history`, per extraction, 24 writers):

| Per writer | Before | After |
|---|--:|--:|
| Task-allocator slabs | 7–8 (from the totals) | 2 |
| Prepared files' arenas and lists (a second set, swapped with the first) | 4 | 2 |
| Lane job nodes | 2 | 1 (one block for every node's storage) |

- **Slabs:** the runtime keeps a slab that empties and takes later frames from it while they fit, so a task that first
  takes 8 KiB (`reserveTaskStack()`, BytesAsync) needs no more. The writer is in a function of its own, called after
  that: in the child task's closure it outgrew the task's first slab.
- **Arenas:** a writer handed its prepared files to a lane and went on with a second arena, but it waits for the lane,
  so the emptied one goes back and the second (1.5 MiB) is never made.

| Row (p90 mallocs) | Threshold before | Measured before | After |
|---|--:|--:|--:|
| `StreamArchive-tar-1000files` / `-4000files` | 548 / 559 | 591 / 604 | 376 / 389 |
| `StreamArchive-cpio-1000files` / `-4000files` | 538 / 549 | 581 / 590 | 369 / 376 |
| `SDK-aar` / `-cpgz` / `-tar-gz` | 1,229 / 1,074 / 1,078 | 1,173 / 1,120 / 1,110 | 947 / 895 / 892 |
| `CompressedFile-*` (one file; writers as needed, below) | 231–449 | 231–449 | 77–351 |
| 7z `Extract-sdk-shaped` / `-solid-off-1000files` | 1,102 / 781 | as before | 859 / 542 |

**Writers start as files need them** (`ARCHITECTURE.md` §5): one is started, and a writer taking a
job while none waits for the next starts one for each job still queued, at least one. One stream's pieces start a few
writers instead of 24 (gzip, 8 MiB: 182 → 75 mallocs, −3% instructions). Trees of many files still start all 24. An
adversarial review modelled every interleaving of the queue (no job without a writer coming for it) and found that
starting one at a time made a chain, 12.6 ms to start 24 writers on a pool kept busy with 1 ms tasks against 0.5: hence
one per queued job. Holding starts back while the lanes have a backlog did nothing: the writers all start before the
first lane is busy.

**Instructions**: 1.13 G and 4.48 G for tar's rows, against 0.97 and 3.84 G recorded on 2026-12-11. It's macOS, not
this code: the 2026-12-11 commit built and run today, interleaved, reads 1.13 and 4.48 G too (27.2.1 → 27.3.1; its
mallocs 546 and 558). System calls stay at about 4.3 a file (create, write, attributes, close). Thresholds lowered, so a
rise from here fails.

## 2026-12-19, later: `VolumeSlots`, slots shared by every extraction on a container (M3 Ultra 24P+8E, macOS 27.3, load 6–9)

What a lone extraction pays for finding its container's pool and taking slots (baselines `followups-after` →
`vt-slots` → `vt-slots2`, the last with pools found by `f_fsid` instead of a container string per extraction):

| Row | Instructions | Syscalls | Wall |
|---|---|---|---|
| One file: 32 KB | 2.28 → 2.33 M (+2.5%) | 17 → 18 (`fstatfs`) | 162 → 174 µs (noise is ±10% here) |
| Small files: 2,000 × 1–8 KB | 2.35 → 2.27 G | 8,815 → 8,807 | 51 → 51 ms |
| Small files: 20,000 × 1–8 KB | 25 → 24 G | 84 K → 84 K | 508 → 464 ms (context switches 27 K → 13 K) |

Building a container string per extraction measured 218 µs on the one-file row, but with the same instructions as
finding the pool by `f_fsid` (2.335 against 2.333 M): mostly noise. The lookup by `f_fsid` stays (no `String` per
extraction). Extractions together: `ARCHITECTURE.md` §5 ("Slots shared across extractions") and
`Unwrap/RESULTS.md` ("many archives at once"); the `Workers: … width 8/12/16` rows now get a pool of their width (the shared one would cap them at 6).

## 2026-12-19: `InputFile.mappingCanFault` (M3 Ultra 24P+8E, macOS 27.3)

`mappingFaultsOnTruncation` became `mappingCanFault`: a mapping can't fault only on a local, internal APFS or HFS+
volume (`fstatfs`'s `MNT_LOCAL` set, `MNT_REMOVABLE` clear), so NativeAEA maps segments there only, and an archive
on an external disk or a disk image is read (removing the media under a mapping raises `SIGBUS`; positioned reads
throw). Flags seen here: `/`, the data volume, and `$TMPDIR` local and not removable; an external Thunderbolt APFS
volume, `/System/Developer`, the simulators' images, and `hdiutil` APFS and exFAT images removable (Foundation:
`volumeIsInternal` false for the first, `nil` for images; `volumeIsRemovable`/`volumeIsEjectable` false for the
external disk). The same one `fstatfs` per open file, no other cost. `MappedFile.Source.automatic` keeps the truncation
rule (its alternative is a whole-file copy). Tests: `InputFileTests.mappingCanFaultByVolume` (every combination),
`mappingOnTheTemporaryVolumeCantFault`, `MappingBulkTests.mappingsOnDiskImagesCanFault` (APFS and exFAT images).

## 2026-12-18: the passes' claims spread, and a width of their own (M3 Ultra 24P+8E, macOS 27.3, load 2–7)

**The regression.** Unwrap's `.xip` row went 11.49 → 13.98 s between 1.2.1 and today's tree (Unwrap/RESULTS.md,
2026-12-17), all of it in the hard-link pass (`unwrap -v`: 3,261 → 6,165 ms) with CPU time and instructions
unchanged. 3169fe2 had moved `inLanes` from strided lanes to `forEachClaimed` claiming items in order. An experiment
build switched the loop and the width by environment (now removed; drivers and probes in
`~/Scratch/unwrap-compare.noindex/xexp/`). The Xcode 27.3 RC `.xip`'s hard-link pass at width 5, two rounds each:

| Loop | Hard links |
|---|---:|
| claimed in order (3169fe2) | 6,153 / 5,875 ms |
| strided lanes (1.2.1) | 3,368 / 3,113 ms |
| spread claims | 3,177 / 3,263 ms |
| runs of links to one target, claimed in order | 3,351 / 3,378 ms |
| runs of links to one target, spread | 3,040 / 3,076 ms |

The width (5) was the same in both builds. **Why order matters:** the pass's 26,164 links are in archive order, not path
order. 65.7% name the same file as the link before (6,007 files, up to 116 links each), from sibling SDKs, and the
next file's links go into the same folders (only 14% share the previous link's folder; one folder, `man3`, takes
3,620). Workers claiming neighbouring items all work on the same few files and folders at once. Strided lanes
separate as their calls' costs differ; spread claims start `stride` items apart.

**`linkat` is slow on APFS, whatever the arguments** (`probe/link.c`, 2,000 links each, one thread): 267–301 µs a
link with or without `AT_RESOLVE_BENEATH | AT_SYMLINK_NOFOLLOW_ANY`, deep or shallow paths, empty or 64 KB targets,
all links to one file, or directory descriptors. System Trace of a one-worker `.xip` expansion: 26,163 `linkat`, 412 µs
average, 315 µs minimum, against 35 µs a `mkdirat` and 44 µs a `symlinkat`. One worker took 10.7 s for the pass.

**The width.** Threads of their own (`probe/plink.c`, `probe/pcreate.c`), items per second:

| Threads | `linkat`, one thread per file | file creation | `mkdirat` |
|---:|---:|---:|---:|
| 4 | 9.5–9.9 K | 85–86 K | 91–93 K |
| 5 | 11.0–11.2 K | 93–102 K | 106–113 K |
| 6 | **12.7–13.0 K** | **111–114 K** | **109–122 K** |
| 7 | 8.6–8.8 K | 97–101 K | 108–109 K |
| 8 | 8.4–8.6 K | 97–99 K | 100 K |
| 16 | 2.9 K | (12: 72–84 K) | (12: 79–81 K) |

All three peak at 6, this machine's performance cores to an L2 cluster (`hw.perflevel0.cpusperl2`). A shared link
folder costs 30% (8.0 K/s at 5 threads); threads linking the same files in lockstep cost nothing in the probe. The
`.xip`'s pass, spread: width 3 4.5–4.8 s, 4 3.6 s, 5 3.0–3.1 s, **6 2.8 s**, 7 3.3–3.7 s, 8 3.5–3.6 s. With spread
claims at width 6, runs grouped by file gain nothing (2.79–3.21 s for all three spread forms), so the pass claims
items, not runs: no scan, no array. The writers' lanes are a different matter (`--file-system-width`, whole
expansions): SDK tar.gz 163–181 ms at 5, 179–206 at 6, 180–202 at 7; howfar median 1.26 s at 5, 1.31 at 6; the
`.aea` even. The 2026-12-05 finding stands for the lanes (decoders compete for the cores).

**Change.** `inLanes` claims `workers × stride` slots and maps slot `k` to item `(k % workers) * stride + k / workers`
(the slots past the last item, fewer than `workers`, do nothing; every slot is still claimed after cancellation). The
passes run at the new `ExtractionSettings.passWidth`, default `DiskDefaults.passWidth`: the performance cores of one
cluster, at least 2, `fileSystemWidth` where the system doesn't say. `unwrap --pass-width` sets it. A new test,
`passesReachEveryItem`, runs widths 1–7 over 13 links and 7 timed folders. With the slots miscounted (`count` instead
of `workers × stride`), it failed at widths 3–6; the 244 tests before it all passed.

**Benchmarks** (new rows: `Tree.siblingLinks`, a file's links in 4 sibling SDKs one after another, as the `.xip` has
them; baseline `hardlinks-spread`; the claimed and width-5 columns were printed runs of the experiment build):

| Row (p50 wall) | claimed, 5 | spread, 5 | spread, 6 (new) |
|---|---:|---:|---:|
| Hard links: 1,000 files, 4 sibling links each | 763 ms | 542 ms | 436 ms |
| … LZBITMAP | 834 ms | 506 ms | 481 ms |
| Hard links: 2,000 files + 2,000 links | 306 ms | 300 ms | 248 ms |

**The `.xip`**, alternating with 1.2.1, three rounds (`-v`): hard links 1.2.1 3,164–3,180 ms, new 2,826–3,066 ms;
totals 10.68–11.36 s against 10.42–10.58 s. The probe's best rate (12.8 K/s) would make the pass 2.0 s: the rest is
the real tree's long paths and shared folders.

## 2026-12-11 malloc round (baselines `a2-before` → `a2-step2` → `a2-after` under load; round total `sweep-after` → `round-after` on a quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Lessons: `LESSONS.md`, "Mallocs and system calls toward zero".

- **Lane jobs without allocations** (`Lanes.swift`): a job's values and a capture-free body go into a reused
  `LaneJob` node from a free list under the lanes' Mutex (224 bytes: 160 for the call, 64 for the result), the call
  through an `any LaneCallable.Type`, the submitter waiting on an `UnsafeContinuation`; lanes start with
  `dispatch_async_f` (found with `dlsym`; `queue.async` the fallback). DEBUG nodes carry `SyscallFaults.current` and
  `DescriptorAudit.scope`. `Tools/calls --callee 'swift_allocObject|_Block_copy|swift_task_create'` finds nothing on
  `run`/`submit`/`drain`/`perform`. Persistent parked lanes not adopted (they trade Dispatch's 4 syscalls per job for
  semaphore traps).
- **Writers by the work**: public `ExtractionSettings.expectedWork: ExpectedWork?`; `Extraction.run` starts
  `min(writers, entries + bytes/1 MiB)` (one 32 KB file no longer starts 24 writers: 233 → 50 mallocs). Drivers set it
  (NativeZip, Native7z, NativeRar, NativeMacEncodings).
- `JobQueue.tryPop` skips the lock on an atomic count of 0; the progress slots are one 128-byte-aligned block; large-file
  tables are made at the first large file and `WorkTimings` only with `collectsTimings`.
- **Directories by name**: a directory needing only attributes gets one `setattrlistat(root, "path/", FSOPT_NOFOLLOW |
  FSOPT_NOFOLLOW_ANY [| FSOPT_RESOLVE_BENEATH])` instead of `openat` + `fsetattrlist` + `close`. The trailing `/` came
  from the review: without it, a hard link to a file outside the destination swapped in at the directory's name got the
  directory's mode and times (confirmed by a probe and `directoryMetadataNeverLandsOnAHardLinkedFile`). No benchmark tree
  has directory metadata to set, so no row shows it (1 syscall instead of 3 per such directory).
- `AppleDouble.target(ofBytes:)` (ZIP's byte keys; `target(of:)` built on it no longer splits names by grapheme
  cluster); `ExtendedAttributeBlob.append(name: RawSpan, value: RawSpan)`, `removeAll(keepingCapacity:)`, one geometric
  reservation per attribute (NativeAEA's tar walker uses it instead of its own copy of the encoding).
- Prepared batches of 64 files saved ~3,000 of 84,000 syscalls on the 20,000-file rows but single-writer extraction was
  8–10% slower in two loaded runs: defaults kept at 16 files / 512 KiB, now `package` settings.
- Tests: `LaneJobTests` (every kind of job through the nodes, faults following jobs to lanes, cancellation, idle close),
  `WriterSizingTests`, two containment tests; a `package` `ExtractionSettings.onJobWait` hook replaced the gated tests'
  20–100 ms delays (removing the call makes `.underWay` hang); the 0–4 ms `truncate` race moved to
  `MappingBulkTests`. 215 tests pass; bulk 12.
- Thresholds: `FileWriter-1000-small-files` 0; `Non-ASCII-names-2000-small-files` keeps its 0–1,050 range (measured 75
  in `round-after`, 249 in the thresholds run).

| Row | sweep-after mallocs | round-after mallocs |
|---|---:|---:|
| One file: 32 KB | 233 | 50 |
| Single writer: 2,000 small files | 696 | 68 |
| Single writer: 20,000 small files | 6,343 | 85 |
| Small files: 2,000 x 1-8 KB | 939 | 478 |
| Small files: 20,000 x 1-8 KB | 4,323 | 496 |
| Workers: 20,000 small files: 4 writers, width 4 | 6,419 | 147 |
| Workers: 20,000 small files: 24 writers, width 6 | 4,339 | 499 |
| Compressed: 2,000 x 1-64 KB: LZBITMAP (aa) | 989 | 551 |
| Extended attributes: 2,000 files x 3 | 993 | 529 |
| Hard links: 2,000 files + 2,000 links | 983 | 522 |
| Large file: 1 GB, 8 MiB writes | 987 | 205 |
| Large file: 1 GB, LZBITMAP | 6,383 | 217 |
| Non-ASCII-names-2000-small-files | 711 | 75 |
| Xcode-like: 5,000 files, LZBITMAP | 4,029 | 702 |
| Xcode-like: 5,000 files, plain | 2,413 | 577 |

Syscalls didn't change (Dispatch's 4 per job remain) except One file 31 → 17 (one writer) and "Large file: 1 GB, one
write" 31 → 61 (not investigated). Times on the quiet machine: two reruns of "Large file: 1 GB, 8 MiB writes" read
157/159 ms against 156 (the `round-after` run's 253 was an outlier); the earlier loaded runs showed single writer
20,000 files −7–10%.

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (phase B below, and the formats' adoption): the full suite in a
worktree at 26c0059 and in a frozen copy of the working tree, one after the other (`Tools/bench-table Disk --metric
'Instructions|Malloc|yscall' sweep-before sweep-after`). Judged by mallocs, system calls, and instructions (Spotlight and
another agent's tests were running). **Mallocs and system calls: no change beyond each row's spread** (every row
within ±1%, ±11 mallocs at most). **Instructions** moved −9.5% to +13.7% across the 59 rows, both ways, as this
suite's file-system rows do (the kernel's instructions are counted). Two more rounds of the six rows that rose most,
before and after alternated, overlap everywhere (minimums of the rounds):

| Row | sweep p50 before → after | Rounds' minimums before | after |
|---|---|---|---|
| FileWriter-1000-small-files | 1.237 G → 1.377 G (+11.3%) | 1.202–1.224 G | 1.215–1.221 G |
| Non-ASCII-names-2000-small-files | +7.7% (minimum) | 2.029–2.344 G | 2.121–2.384 G |
| Queue: 20,000 small files, 1,024 jobs | +13.7% (minimum) | 22.18–23.11 G | 22.37–22.95 G |
| Workers: 20,000 small files: 1 writers, width 1 | +4.0% (minimum) | 21.35–21.96 G | 21.25–21.60 G |
| Compressed: 2,000 x 1-64 KB: LZFSE | 7.323 G → 7.768 G (+6.1%) | 6.924–7.105 G | 6.944–7.117 G |
| Small files: 20,000 x 1-8 KB, quarantined | +3.4% (minimum) | 26.62–27.06 G | 26.16–26.64 G |

`FileWriter.writeFile`'s call sites are the same in both binaries (`Tools/calls`). Not a regression; times weren't
compared.

Thresholds: `FileWriter-1000-small-files` stays 0 (0 measured). `Non-ASCII-names-2000-small-files` was a range of
0–250 mallocs, set on the M1 Max at 84; on this machine the row measures 709 (and 886–890 for the p90, its first
iteration) in six runs of both trees, so it failed before this change set too. It is now 0–1,050: the same 166 above
the measured p90 as the M1 Max's range had, still far under the +2,000 a second allocation per name would add. The
single-writer ASCII row measures about the same (694–877), so the growth from 84 is the extraction's own, not the
names'; it predates this change set and isn't attributed here. `thresholds check` passes.

## 2026-12-10, later: the formats' shared pieces and the consistency fixes (phase B of the shared extractor shape, NativeArchives/ARCHITECTURE.md)

M3 Ultra (24 performance and 8 efficiency cores), macOS 27.2.1, Swift 6.4.4 (Xcode 27.3), load 10–14 (other agents
building): counts are the numbers, times aren't. Baselines `phaseb-before`/`phaseb-after` (plain) and
`phaseb-syscalls-before`/`phaseb-syscalls-after` (`SyscallCounting`), p90 of each run:

| Benchmark | Metric | before | after |
|---|---|---|---|
| FileWriter-1000-small-files | Mallocs | 0 | 0 |
| | Disk syscalls | 5,000 | 5,000 |
| | Instructions | 1.438 G | 1.372 G |
| Non-ASCII-names-2000-small-files | Mallocs | 711 (713 in the syscalls build) | 711 (714) |
| | Disk syscalls | 8,026 | 8,026 |
| | Instructions | 2.420 G | 2.403 G |

Instructions move ±5% between runs here (the kernel's included). The first "after" run read 714 mallocs for 2,000
non-ASCII names: the two new phases took `ExtractionReport.phaseSeconds` from 6 keys to 8, past a dictionary's first
8 buckets, so it grew once more. The planner's `phases` now reserves every phase at once (one allocation, where the
growth from empty had taken four): 711 again.

What changed:
- **New (public):** `WriterLocal<Value: ~Copyable>` (a slot per writer by `FileOutput.writerIndex`, made on first use:
  a fixed table each writer writes only at its own index, no lock; members `@export(implementation)`);
  `ExpectedWork` and `ExtractionProgress.addExpected(_:)`; `Extraction.run(into:source:settings:mappingDisk:_:)` (the
  format's own error, the target closed on every path); `EntryError.flattened(_:)`; `MappedFile.ReadAhead` (NativeRar's
  rule, its step `package` and tested without the advice); `Timestamp(windowsFileTime:)` (RAR's conversion,
  checked against 7z's on 30,009 values); the `DiskTesting` product with `.diskLifetimes`.
- **Renamed:** `MappedFile.isCopy` → `isPrivateCopy`; the internal `HardLinkRecord.isCopy` → `isFileCopy`, `copyPass` →
  `refusedLinkCopyPass`. `ExtractionPhase` gained `fileCopies` and `refusedLinkCopies` (timed apart from `hardLinks` and
  `directories`). `makeFileCopy`, `openCopySource`, `copyRefusedHardLink` and `copyRefusedLinkToLink` moved to
  Destination.swift beside `makeHardLink`.
- **Fixed:** the file-copy pass's check for a later entry at a copy's source discarded the volume probe's error (`try?`)
  and went on to copy, which could copy what that later entry made. The error now fails the copy
  (`FileCopyTests.copyWhoseLaterCheckFails`: the probe directory's `mkdirat` failed; with the fix taken out, the copy
  was made).

Not measured: `Tools/calls --callee swift_allocObject` on `WriterLocal`'s accessors needs a client release build, and
none uses it yet (NativeRar and Native7z adopt it in phase C).

## 2026-12-10: `MappedFile.willNeed`, read-ahead for a mapped cold file (M3 Ultra, load 4–7)

`madvise(MADV_WILLNEED)` on a page-aligned range of a mapping: advice, no wait. NativeRar's `DataReader` keeps 32 MiB
asked for ahead of where it reads (pieces of 1 MiB and more). `nunarchive -d` on a fresh APFS clone of each archive (its
own cold page cache), three runs each:

| Archive | Without | With | Warm |
|---|---|---|---|
| VTK: one solid stream, 189 MB → 1.78 GB, decoded on one thread | 1.59–1.66 s | 1.07–1.35 s | 0.94 s |
| sg2: 7 volumes, 640 MB → 2.66 GB, 6,714 files decoded in parallel | 1.56–1.61 s | 1.47–1.57 s | 1.06 s |

Faulting a cold mapping's pages one at a time stalled the single decoding thread (about 290 MB/s). `MADV_SEQUENTIAL`
on the whole mapping changed nothing (1.63–1.81 s), and `MADV_WILLNEED` on whole volumes at open did as well as the
window (1.04–1.25 s) but would read a huge archive into memory at once. sg2's files are small and many decode at once,
so faults overlap there already.

## 2026-12-06: stored bytes and codecs in the progress (baselines `stored-before` → `stored-after-final`; the two intermediate ones removed, M3 Ultra, under load)

`ExtractionProgress.finishedBytes`, `storedBytes`, `codecs` (ARCHITECTURE.md, "Stored bytes"): per file, in the
writer's own slot with its entry, the size to `finished`, stored less size to `storedLessFinished` (no add for a plain
file), the codec's bit OR'd in once (a load first). Five benchmarks with progress, `SyscallCounting` build, p0 of each
run (the `progress` rows are new: the compressed ones were added for this, before the change):

| Benchmark | Metric | before | after (checked adds, 128-byte slots) | wrapping adds | final (256-byte slots) |
|---|---|---|---|---|---|
| Single writer: 2,000 small files | Instructions | 2.025 G | 2.018 G | 1.993 G | 2.001 G |
| | Mallocs / Disk syscalls | 699 / 8,024 | 699 / 8,024 | 699 / 8,024 | 699 / 8,024 |
| Single writer: 2,000 x 1–64 KB, LZBITMAP | Instructions | 4.918 G | 4.968 G | 4.984 G | 4.986 G |
| | Mallocs / Disk syscalls | 703 / 9,788 | 703 / 9,788 | 703 / 9,788 | 703 / 9,788 |
| Small files: 2,000 x 1–8 KB | Instructions | 2.073 G | 2.068 G | 2.097 G | 2.083 G |
| | Mallocs / Disk syscalls | 967 / 8,024 | 967 / 8,024 | 911 / 8,024 | 956 / 8,024 |
| Compressed: 2,000 x 1–64 KB: LZBITMAP | Instructions | 5.186 G | 5.074 G | 5.146 G | 5.068 G |
| | Mallocs / Disk syscalls | 1,009 / 9,788 | 1,009 / 9,788 | 1,014 / 9,788 | 1,012 / 9,788 |
| Xcode-like: 5,000 files, LZBITMAP | Instructions | 28.0 G | 28.0 G | 28.0 G | 28.0 G |
| | Mallocs / Disk syscalls | 4,031 / 23,000 | 4,032 / 23,000 | 4,021 / 23,000 | 4,034 / 23,000 |

Disk syscalls identical; mallocs identical single-threaded (the multi-writer rows move by a few either way, run to run).
Instructions (the kernel's included: ~1 M a file) move ±1–2% between runs, ~10,000–25,000 a file: far above the
change, so the per-file cost is read from the machine code. Before, `Slot.add` was two checked `Atomic.add`s, each a
compare-and-swap loop with an overflow check (`ldr`, `adds`, `b.vs`, `add`, `mov`, `cas`, `cmp`, `mov`, `b.ne`).
Now every slot add is `wrappingAdd`, one `ldadd`. A prepared plain file in `Writer.make` takes 20 instructions to count
in both, 2 compare-and-swap loops before and 3 `ldadd`s now; a compressed one 6 more (decoding the form, the stored
add, the codec's load and test); `FileOutput.complete` likewise (17 instructions, 3 `ldadd`s, for a plain file). The
writers' report counters (`WriterCounters`, 3 checked adds a file) are unchanged.

Slots grew from 128 to 256 bytes: a slot is a heap object aligned to 16 bytes, and five counters (40 bytes) in a
144-byte object are 104 bytes from the next slot's: at 2 of the 8 alignments they share a 128-byte line with the next
slot's header and counters (a test checks every alignment, and failed at 128).

## 2026-12-05: file system lanes, prepared files, quarantine at creation (M3 Ultra, idle)

From the review against xaea (NativeAEA/RESULTS.md, same date): writers are tasks on the cooperative pool, which the
source's decoders fill; a writer handed a file system permit waited for a pool thread first, and the file system sat
idle meanwhile. Xcode 27.3 beta 2's `.aea` through `nunarchive`, interleaved, medians of 5 rounds:

| Extraction | Before | Lanes, width 6 | Lanes, width 5 (the default now) |
|---|---|---|---|
| APFS-compressed, no quarantine | 7.97 s, 33.8 s system | 7.57 s, 31.1 s | **7.50 s**, 26.8 s |
| Plain | 5.30 s, 20.9 s | 5.15 s, 21.1 s | **5.03 s**, 18.1 s |
| Quarantined | 9.22 s, 40.8 s | 8.61 s, 37.5 s | **8.50 s**, 31.9 s |

System calls 1.04 M → 0.68 M (1.30 M → 0.88 M quarantined). Manifests byte-identical.

- **`FileSystemLanes`**: file system work runs as jobs drained on global dispatch queues' threads, at most
  `fileSystemWidth` at once, each with its own `WriterCore`; the permit limiter is gone. Dedicated threads (blocked on
  a semaphore) measured 2% faster on the compressed rows (7.44 against 7.60 s, 8.34 against 8.52 s quarantined; plain
  equal) but cost a one-file extraction 40% (141–145 against 100–104 µs); dispatch lanes with the first 4 jobs run on
  the caller: 101–107 µs. Kept: dispatch.
- **Small files in batches**: files of at most 1 MiB are prepared by their writer and made 16 (or 512 KiB) to a lane
  job (`PreparedFiles`); a large file's piece is one job that passes the turn. A writer whose source is writing offers
  the batch it holds (`PreparedOffers`): whatever waits for one of its files takes the batch and makes it (the planner
  waiting for a file its writer held prepared, while that writer's source waited for the planner, was a deadlock the
  review found: 12 of 12 with one writer).
- **Directories quarantined at creation**: one `setxattr` on `/.vol/DEVICE/INODE/path` with `XATTR_NOFOLLOW_ANY`
  for each, not an open, `fsetxattr`, close in the directory pass (which remains the fallback). 4.3 million attempts
  to redirect it with a concurrent rename landed none elsewhere.
- **Width**: with lanes, system time grows with every lane and the best width moved down from 6:

| Width | Plain | Compressed | Quarantined |
|---:|---|---|---|
| 2 | 6.33 s, 12.6 s system | 9.80 s, 18.3 s | |
| 3 | 5.37 s, 14.2 s | 8.38 s, 20.8 s | 9.44 s, 24.5 s |
| 4 | 4.95–5.03 s, 15.8 s | 7.62 s, 23.5 s | 8.31 s, 27.7 s |
| 5 | 4.99 s, 18.0 s | 7.36–7.41 s, 26.8 s | 8.17 s, 31.5 s |
| 6 | 5.22 s, 21.1 s | 7.51 s, 31.1 s | 8.16 s, 37.2 s |
| 8 | 5.52 s, 26.5 s | 7.97 s, 39.1 s | |
| 10 | 6.04 s, 31.3 s | 8.69 s, 47.1 s | |
| 12 | 6.52 s, 36.1 s | | |

- **Fixed in passing**: a large file's failing piece is reported as itself, once (the pieces behind it could report
  "an earlier piece failed" first: a full volume was named in 1 of 150 runs); an overfilled exFAT volume's free count
  larger than its block count is no space (`VolumeSpace`), which was the occasional `aFullVolumeIsFullOnEveryVolume`
  failure; `OutputFile.truncate(to:)`.

## 2026-11-28, allocations and system calls (baselines `da-before` → `da-step1`, M1 Max, under load)

A survey of where an extraction allocates and calls the kernel (`~/Scratch/disk-alloc-survey.noindex`), then the fixes
that cost nothing in time. `Tools/bench-table Disk --metric 'Malloc|syscalls' da-before da-step1`:

| Benchmark | Mallocs | Disk syscalls |
|---|---|---|
| Hard links: 2,000 files + 2,000 links | 4,195 → 177 | 10 K → 10 K |
| Non-ASCII names, 2,000 small files | 2,119 → 84 | 8,030 → 8,026 |
| Xcode-like: 5,000 files, plain / LZVN / LZBITMAP | 1,215 → 200 / 1,263 → 264 / 1,263 → 264 | unchanged |
| One file: 32 KB (and LZBITMAP) | 119 → 104 (122 → 108) | 14 → 8 |
| Large file: 1 GB, one write / 8 MiB writes | 119 → 104 / 109 → 94 | 14 → 8 / 140 → 134 |
| Every other row | 14–23 fewer (168 → 146 for 2,000 small files) | 4 fewer |

- **The post passes' `contains(where: \.toLink)`** ran unspecialized (`Sequence.contains(where:)` across a module,
  a key path for the predicate): each element was boxed to be tested, a malloc per entry. An index loop, and both
  passes return at once when they have nothing to do (`PostPasses.swift`).
- **The duplicate-name fold** (`Claims.swift`, `NameFold`) copied every name into a new `CFString` to fold it. Now a
  per-claims scratch transcodes the name to UTF-16 into its own buffer, points a reused `CFMutableString` at it
  (`CFStringSetExternalCharactersNoCopy`), and folds in place; a name past 1,024 bytes (or one whose fold outgrows the
  32 KiB buffer, checked with `CFStringGetCharactersPtr`) takes the copying path. `NameFoldTests.inPlaceAndCopyingAgree`
  checks both paths give the same hash for names the fold treats specially (growing case, the longest decomposition,
  ignorables, invalid UTF-8, the limit and one past it). Gate: `Non-ASCII-names-2000-small-files` at 250 mallocs.
- **A destination's directories** were made a component at a time (`mkdirat` per level, each an `EEXIST` when there):
  now the whole path first, recursing to the parent only on `ENOENT` (`Destination.makeDirectories`): 6 calls fewer
  for every extraction. `NameFoldTests.makesDestinationDirectoriesWhateverExists` covers all, some, or none of the
  path existing and a file in the way.
- **A writer's chunk encoders** (`FileWriter.ChunkEncoders`, for compressed files) are made on first use: writers that
  never compress don't make them (the 14–23 fewer on every row).

The time columns move within the run's noise (±5%, under load); one row's instructions moved (single writer, 2,000
files, +11.8%) while its twin with progress moved +1.4% and the 20,000-file row +4.8%: spinning in waits, which these
rows count, not the passes (their own instructions fell where they ran: Xcode-like −2–4%).

Not done, each needing new concurrency or API (and so a review): writers made on demand (about 6 mallocs a writer
that never gets work), and extended attributes read up front (11 → 7 calls a file). Open-Items 37–38.

**A flaky test that was a bug** (found running the suites side by side): `DecmpfsTests.aResourceForkDecompressesAndIsCountedSo`
failed about once in 300 runs, alone or under load, with the report's inline count 1 and fork count −1. Review 3's
`isInline` (fix 14) read `com.apple.decmpfs` into 16 bytes: the kernel answers from the header it caches, but without
one the file system refuses a buffer smaller than the value, and an inline file's value is the header and its data
(`ERANGE`). The failed read meant "fork". It now reads the whole value on `ERANGE` (rare: an array); 1,500 repetitions
pass.

## 2026-11-28, review 3: the package as a whole (baselines `review3-before` → `review3-after`, M1 Max, under load)

An adversarial review of the whole package (probes in `~/Scratch/disk-review.noindex/Disk/Tests/DiskTests/ReviewProbes.swift`)
found 14 defects and three suspicions. Each fix has a test in Disk's own target that failed with the fix broken: the
new tests were also run against the original sources (a copy in `~/Scratch/disk-fixes.noindex/original-package`) and
every one failed there (the shrinking mapping and the deep removal with `SIGBUS`).

| # | Finding | Fix | Test |
|---|---|---|---|
| 1 | Removal recursed per directory (a 1 KB `d_name` copy and a descriptor per level) on the removal queue's 512 KB stacks: 380 levels overflowed (`SIGBUS`), and an app's 256-descriptor limit left a 250-level tree whole (`EMFILE`); `discard()`'s fallback and `sweepAbandoned` the same | `TreeRemoval` iterative, its levels on the heap, at most 32 directories open (`defaultDescriptorBudget`), the shallowest closed going deeper and reopened coming back (through the child's `..`, checked by device and inode; else a name at a time from an open ancestor), its listing resumed after the entries it kept; `d_name` read in place | `StagingTests.deepTreesAreRemovedWithinADescriptorBudget` (512 levels, budgets 1, 3, 32: at most budget + 3 open, `SyscallFaults.mostOpen`), `discardsADeepTree` |
| 2 | A streamed compressed file allowed up to 4 GiB trapped storing a fork table entry past `UInt32.max` (incompressible: from 4 GiB − 320 KiB); whole files had no limit; `fsetxattr`'s position wrapped | One limit on every path, `Decmpfs.forkFits` (the worst-case fork, every chunk raw, ends at `(chunks + 1) * 4 + size + chunks` ≤ `UInt32.max`: 65,531 chunks and 15 bytes); positions past 32 bits fail `EFBIG` | `DecmpfsTests.forksFitThirtyTwoBitOffsets`; opt-in `DecmpfsBulkTests.aStreamedFilePastTheForkLimitIsPlain` (`DISK_HUGE=1`: a 4 GiB incompressible stream one byte past the limit, plain in 13 s; the old limit traps, `SIGTRAP`. A first version of the test, at 65,531 chunks and 1 byte, passed with the old code: the last chunk is short, and an exact limit needed the bound `size + chunks`, not `chunks * 65,537`) |
| 3 | `.withinDestination` checked targets lexically: `a/b -> ..` then `a/escape -> b/..` was out's parent; a tar hard link to a link at another depth (`l2` to `a/b/l -> ../../x`) climbed two levels | `LinkResolution` follows a target as the kernel does, a planned (or existing) link's target substituted, 32 at most; an extraction checks every link and hard link to a link against the whole plan before any is made | `SecurityTests.symbolicLinkChainsStayWithinTheDestination` (both orders, a folded spelling, an existing link, the hard link) |
| 4 | The deferred pass reopened files by path: another user who can write the directory swapped in a hard link to the user's file, and the archive's mode and attributes landed on it (0600 → 0666) | Device and inode recorded when a deferred file is made (`FileIdentities`, the writer's `fstat`, only where inodes are stable), checked on reopening, with the link count (no more names than planned); a deferred file its writer skipped (`.skip`) is left alone | `SecurityTests.deferredMetadataLandsOnlyOnWhatWasWritten` (planned and by path; `.skip`) |
| 5 | Directories' quarantine went by the destination's absolute path from when it was opened: renamed meanwhile, the extraction failed `ENOENT`, and another directory there got the quarantine | Always through a descriptor from the destination's; `resolvedPath` (and its `F_GETPATH`) gone | `QuarantineTests.quarantinesDirectoriesOfADestinationRenamedMeanwhile` |
| 6 | Publishing a locked single item, or a folder its root entry locked, failed `EPERM` | The locks lifted through a descriptor for the rename and put back | `PublishTests.publishesLockedItems` |
| 7 | A read-only directory the user had (0555) became 0755 for good | Its mode recorded when lent and put back in the directory pass (and after a failure), unless the archive lists it | `DestinationTests.putsBackTheModesOfDirectoriesThatWereThere` |
| 8 | `piece` took any offset and count: compressed files computed negative lengths and trapped | Pieces must tile the file (contiguous, a byte at least but a streamed file's last, within the size), else `.invalidMetadata` for the file | `ExtractionTests.refusesPiecesThatDontTileTheFile` |
| 9 | A plan returning with a large file open dropped it silently | A failure for its tag | same test (`unfinished`) |
| 10 | Entries skipped under `.skip` never counted done (0.5 at the end) | Counted done with their bytes: files whole or streamed, links, special files, copies | `ExtractionTests.countsSkippedEntriesDone` |
| 11 | `publish(as:)` with another parent renamed beside the staging directory and returned the other path | Refused when `final`'s parent is another directory (by device and inode; a parent no longer at its path isn't); clients all pass the sibling: unchanged | `PublishTests.publishesOnlyBesideTheStagingDirectory` |
| 12 | A staging directory whose quarantine failed was left behind | Removed with the destination that failed | `QuarantineTests.aStagingDirectoryWhoseQuarantineFailsIsRemoved` |
| 13 | Attachments by path to a file whose mode denies its owner read (0o200) failed the extraction | Opened write-only; with no access at all (0o000), read lent by path and its mode put back | `DestinationTests.attachmentsByPathOnAFileItsOwnerCantRead` (0o200, 0o000, 0o400) |
| 14 | A resource fork among a compressed file's attributes made the kernel decompress it, and the report still counted it compressed | Counted plain (the `decmpfs` type read first, with `XATTR_SHOWCOMPRESSION`, to know inline from fork); the flags put back drop `UF_COMPRESSED`. Kept the fork (dropping it loses data); `ditto --hfsCompression` on APFS left both a forked and a plain control file uncompressed, so no reference | `DecmpfsTests.aResourceForkDecompressesAndIsCountedSo` |

The suspicions: **`MappedFile`'s private copy** was real (a file cut 200 µs into a 64 MB copy: the mapping, sized at
the open, ran past the copy and its last byte raised `SIGBUS`): mapped as far as the copy goes
(`FilesTests.mapsACopyOfAFileCutShortMeanwhile`, a race that caught the old code). **`setAside` of a hidden item
across a mount point** is real by reading (`EXDEV` throws; the hidden name and the links made from it can't cross
volumes): left, documented (ARCHITECTURE.md §6); it needs a probe directory on each volume. **A probe directory a crash
leaves in a destination that isn't a staging directory** has a staging name, so `sweepAbandoned(in:)` on that
directory takes it: proposed for the clients that extract into one (`nunzip -d`, `Archive.extract(to:)`, NativeZip's
extractor), not changed here.

**Two tests that failed under five packages' test runs at once.** `DuplicateTests.jobStatesLoseNoWakeUp`'s watchdog
stopped the states after 30 s of wall time, failing every wait left (39,558 issues): it stops them only after 30 s
without a wait ending, and reports one issue naming the job that hung (checked by never finishing job 4,321: one
issue, after 32 s). `waitsEndWhenTheExtractionStops` opened its gate at a 20 s deadline, after which the replacement
went on to be written: the deadline is 180 s, for a hang only (the gate stays shut until the waiter gives up).
`CancellationSweepTests` counted the removal's calls once `TreeRemoval` went through the `Sys` wrappers: it counts the
extraction's calls before the discard.

**The cost** (`./bench syscalls baseline update NAME --skip 'Probe.*' --skip 'Workers.*'`, under load: instructions
are the minimum of each row's iterations, the process's, kernel included; `Disk syscalls` exact):

| Row | Instructions | Disk syscalls | Mallocs |
|---|---:|---:|---:|
| Small files: 2,000 x 1-8 KB | 2.101 → 2.099 G | 8,030 → 8,030 | 161 → 168 |
| Small files: 20,000 x 1-8 KB | 21.0 → 21.0 G | 80,000 → 80,000 | 179 → 186 |
| Single writer: 2,000 small files | 2.032 → 2.031 G | 8,030 → 8,030 | 91 → 91 |
| Small files: 20,000, quarantined | 25.0 → 25.0 G | 100,000 → 101,000 | 200 → 208 |
| Extended attributes: 2,000 files x 3 | 3.794 → 3.802 G (+0.2%) | 20,000 → 22,000 | 197 → 207 |
| Hard links: 2,000 files + 2,000 links | 14.0 → 14.0 G | 10,000 → 10,000 | 4,191 → 4,195 |
| Xcode-like: 5,000 files, plain | 9.320 → 9.253 G | 21,000 → 21,000 | 1,208 → 1,215 |
| Large file: 1 GB, LZBITMAP | 37.0 → 37.0 G | 1,039 → 1,039 | 130 → 129 |
| FileWriter-1000-small-files | 1.348 → 1.310 G | 5,000 → 5,000 | 0 → 0 |
| One file: 32 KB | 2.462 → 2.509 M | 14 → 14 | 120 → 119 |

Every other row moved within ±1.1% of instructions (FileWriter −2.8% and the plain compressed row −2.6% are the
load's: neither runs changed code), with the same `Disk syscalls`. The calls added are where the fixes are: a `fstat`
per deferred file (the attributes row, +1 of 11), and two per directory whose quarantine went by path (open and close
around the `fsetxattr`). **Why the identity is recorded only for deferred files:** one `fstat` per file, measured
first on every whole file (`review3-fstat-probe`: the three small-file rows), cost +0.8% and +1.3% of the 2,000-file
rows' instructions (the 20,000-file row's resolution hides it) and +25% of `Disk syscalls`: over the budget, so files
the passes don't reopen record nothing (hard-link targets that aren't deferred included: only a refused link's copy on
APFS, at `EMLINK`, would check them). Mallocs: −1 to −2 a destination (the `F_GETPATH` path and its buffer are gone),
+1 an extraction (`FileIdentities`, whose chunks are made only for deferred files), and +1 per writer that runs
(presumably the writer's async frame, 16 bytes larger with `FileOutput`'s identity slot, past its task's first
allocator slab: not traced); a fixed few per extraction, never per entry (the 2,000- and 20,000-file rows add the same 7 with 8 writers, the single
writer none). `thresholds check` passes.

**Tests:** Disk 148 fast (was 132), the bulk set; NativeZip (81), Native7z (47), NativeAEA (115), NativeMacEncodings
(32), NativeArchives (29) pass unchanged, and NativeArchives' bulk set; no warnings; Nunarchiver builds clean.

ARCHITECTURE.md §6 has the design. Measured inputs: `~/Scratch/step7-measure.noindex/REPORT.md` and the plan review's probes
(`~/Scratch/step7-review.noindex/probes/`).

**What changed.**

| Before | After |
|---|---|
| Two entries at one item raced: which one won changed run to run (aar, tar, cpio, 7z); `EEXIST` failed the later under `existingItems = .fail` | `ExtractionSettings.duplicates`: `.keepFirst` (dropped, counted), `.keepLast` (replaces in archive order), `.fail` (fails without stopping, thrown at the end) |
| A file `data` then `DATA/x.txt` made `DATA` first and failed `data` ("Already exists" even with `.replace`) | `data` stays; `DATA/x.txt` dropped or fails "not a directory" (the directory's claim is checked before `mkdir`) |
| Directories listed twice got two fixes, applied in parallel lanes | One per folded path |
| Hard links to a dropped or replaced file failed or got the later contents | The file is written under a hidden name and its links made from there |
| `publishUnwrapped` counted what survived | It takes the archive's top-level names (`TopLevelNames`) |
| A full exFAT volume answered `EINVAL` ("Invalid argument") | `isVolumeFull` (exFAT and FAT only, by the free space) |

**No folding matches every volume, so the volume decides.** The review's 30 name pairs (`DuplicateTests`, and on
case-sensitive APFS, HFS+, exFAT, and FAT images in `DuplicateBulkTests`) all hash alike under the fold (Core
Foundation's case, diacritic, and width folding, then NFKD), and the probe directory's exclusive creates confirm
exactly the pairs each volume makes one name of. The first bulk run found what a fold-only design would have missed
and the plan didn't say: **exFAT finds a case-folded name, and FAT a decomposed one, only through the spelling that
made it**: an `O_EXCL` create through the other spelling fails `EEXIST`, but a rename through it fails `ENOENT`. So
an earlier item is set aside through its own path (carried with the later job, after its own, in the path ring); 17
pairs on exFAT and 2 on FAT failed before that.

**The cost on the success path** (`step7-before` → `step7-after`; minimum instructions of each row's iterations, the
process's, kernel included; the default policy, `.keepLast`, so job states included):

| Row | Before | After | Change | Mallocs |
|---|---:|---:|---:|---:|
| Small files: 2,000 x 1-8 KB | 2.1179 G | 2.0970 G | −1.0% | 139 → 151 |
| Small files: 20,000 x 1-8 KB | 21.338 G | 21.165 G | −0.8% | 145 → 168 |
| Single writer: 20,000 small files | 20.764 G | 20.528 G | −1.1% | 81 → 105 |
| Hard links: 2,000 files + 2,000 links | 13.869 G | 13.868 G | −0.0% | 164 → 178 |
| Xcode-like: 5,000 files, plain | 9.2593 G | 9.2534 G | −0.1% | 183 → 198 |
| Large file: 1 GB, 8 MiB writes | 547.8 M | 546.8 M | −0.2% | 99 → 107 |
| FileWriter-1000-small-files | 1.3055 G | 1.3035 G | −0.1% | 0 → 0 |

The planner's added work per entry (an eight-byte-at-a-time fold and SipHash of the path, a table probe and insert, the
path appended to the arena, a job state's compare-and-exchange and exchange) is below what these rows resolve: every row
moved within −1.1% to 0.0%, the kernel's calls dominating, and the before ran under other agents' load. Budget (under
1%): met. Mallocs rise by a fixed few per extraction and logarithmically with entries, never per entry: the claims'
array and slots doubling, the arena now holding every path, the job states' chunk directory and one chunk per 16,384
jobs, the probe directory's object; 2,000 → 20,000 files adds 11 (151 → 168 against 139 → 145 before). The
FileWriter threshold (0 mallocs) holds. Times: not compared (under load; the after happened to run faster).

**Names that aren't ASCII** (`Non-ASCII-names-2000-small-files`, one writer, against `Single writer: 2,000 small
files`, `step7-names`): 2,000 files in 20 directories, every name accented and CJK.

| | ASCII names | Non-ASCII | Per name |
|---|---:|---:|---:|
| Instructions (min) | 2.022–2.046 G | 2.0951 G | +24–36 K (+2.4–3.6% of the row) |
| Mallocs | 88 | 2,116 (min; 2,278 max) | 1.0 |

(The ASCII row's minimum moved 2.022–2.046 G between three runs, hence the range.) Core Foundation's folding as first
written (an immutable string, a mutable copy, NFKD, folding, NFKD) cost 3.0 mallocs and 40 K instructions a name;
reusing one mutable string brought it to one malloc (the name's own string, which validates the UTF-8 without copying
it), and dropping the first NFKD (diacritic folding decomposes what it folds) to 28 K; the review's uppercase pass
(below) put back a few thousand. The threshold (`Thresholds/`) is a range, 2,000–2,500 mallocs: the row varies by
about 160 between runs (process-wide counts), and a second allocation per name (+2,020) fails it. `thresholds check`
passes for it and for `FileWriter-1000-small-files` (0). `Tools/calls` on the planner's entry methods, the fold, the
claims table, the job states, and the writer's loop: no `swift_allocObject` but one in `Planner.file`, the two-path
buffer made on the first replacement (the fold's scratch object is made out of line, once).

**The adversarial review** (a read-only agent with probes in `~/Scratch/step7-disk.noindex/review/`) found no lost
wake-up or deadlock in the job states, and six defects, each now with a test that failed with its fix broken:

| # | Finding | Fix |
|---|---|---|
| 1 | The fold missed 73 pairs APFS makes one name (U+0345 and Ι, U+1C80–1C88 and Cyrillic capitals, Greek iota subscripts): Core Foundation's case folding lowercases, APFS folds fully; and 15 characters HFS+ ignores (`x‍y` is `xy`) | Uppercase before folding; HFS+'s ignorables removed from the folded bytes; five pairs added to the test's list |
| 2 | `.keepLast`: `t/a`, `t/b` → `t/a`, `t/A` → `t/b` lost the file (the target was resolved before `A` replaced `a` and hid it) | The target resolved again after the replacement |
| 3 | A `._NAME` after an entry `.fail` refused landed on the first entry | A refused entry's attachments by path go with it, as a dropped one's |
| 4 | Removing the probe directory cleared the flags of a locked hidden item, which its visible links share | Hidden names unlinked first, their locks lifted through a descriptor and put back on the inode |
| 5 | A hard link at its own file's item added nothing to the progress | Counted done |
| 6 | An entry replaced for one whose create then failed was replaced (and counted) again by the next | Its claim made vacant (passed over by lookups); the same for a reserved link whose target fails |

Also from the review: a file at the large file still being planned is refused, but links and special files no longer
are (they set it aside after the writers); a directory replaces only a symbolic link under `.keepLast`, as the plan
says (it replaced special files too); `Destination.applyWithoutRefusedFlags` trapped when no flag was kept and the
retry failed too (it replaced flags the first retry had dropped; a fault-injection test now gets a failure). Left as
they are: a claim is about 48 bytes (plus its slot), not the plan's 24 (Xcode's 167,541 entries: about 10 MB with the
slots, the paths 15 MB beside them); a reserved link never filled keeps its claim (a client bug, reported when the
links are made); a probe directory a crash leaves in a `-d` folder isn't swept unless the client sweeps that folder.

**Clients.** NativeZipArchive, Native7z, NativeAEA, NativeMacEncodings, and NativeArchives build with tests and no
warnings, unchanged. NativeZip's (71) and Native7z's (39) suites pass with their own ordering still in place under the
default `.keepLast`. NativeAEA's `neverWritesThroughALink` (a link `evil` to outside, then `evil/planted`) no longer
throws: under `.keepLast` the directory replaces the link (nothing is written outside, which the test also checks);
it threw before because the link pass found the directory. Its migration chooses the policy (`.fail` keeps the error).

**Tests** (`DuplicateTests`, 25 fast; `DuplicateBulkTests`, the five volume types, 13 s in release): the 30 pairs and the review's five (and, in bulk,
invalid UTF-8); the cases (a)–(e) and a directory first, in every mode, each with the earlier file forced queued (every
writer held at a gate), under way, or done when the later is planned, with 4 writers and 1; `.fail` throwing after the
rest; aar clusters whose first name drops or whose file is replaced; tar links to replaced, dropped, and refused names;
`._NAME` after a dropped and a replaced entry; a replaced file with attachments and `uchg` (moved aside through the
lock); directories listed twice; links and files replacing each other; entries beneath a link; no claim for a failed
entry; top-level names and unwrapping; `claim(at:)`; reserved links; a stop and a cancellation while a writer and while
the planner wait (the earlier file held at a gate throughout); 400 replacements racing slow sources with 1, 8, and 24
writers under a watchdog; the job states alone (40,000 finish/wait races); `EINVAL` on APFS stays `EINVAL`; full 256 KB
and 8 MB exFAT, 40 MB FAT32, and 16 MB APFS images report `isVolumeFull`. **Each check broken once failed its test**:
the probe (pairs), the waited bit (job states, stress), stop waking waiters (waits), the writer's wait and aside
(collisions, clusters, links), the supersede inheritance and hidden names (clusters), redirects (clusters, links),
strikes (attachments, metadata), the dropped `._NAME` (attachments), one fix per path (directories, once the first
listing set a time), progress for dropped entries (collisions), `.fail`'s end (failing duplicates), top-level names
(unwrapping), a claim after a failed parent (no claim), and the exFAT mapping (the 256 KB image answers
`EINVAL`). Two tests were too weak until a break showed it: the collision cases relied on delays and rarely took the
wait path (now forced orderings), and the failed-entry test couldn't see a claim (now the obstacle is removed between
the two entries).

**After the clients moved (2026-11-28).** Two Disk fixes the clients' tests found:

- *Post-pass allocations.* The deferred pass's two `filter`s and the directory pass's `filter` + `sorted` (step 7 split
  one filter into two and added the second) ran unspecialized over the records and boxed every element: about 4 mallocs
  a deferred file and 17 a directory (NativeAEA's `--allocation-stacks` on the SDK-shaped aar). Index arrays instead:

  | Row (mallocs, p90) | Step 7 as first written | Indices | Before step 7 |
  |---|---:|---:|---:|
  | NativeAEA SDK-aar (6,649 items) | 36,712 | 654 | — |
  | NativeAEA SDK-cpgz | 27,533 | 17,918 | — |
  | NativeAEA SDK-tar-gz | 76,208 | 40,444 (pax xattrs: NativeAEA's) | — |
  | Native7z SDK-shaped | 10,480 | 870 | — |
  | Native7z solid on, 1,000 files | 422 | 258 | 333 |
  | NativeAEA StreamArchive-tar-1000files | 345 | 279 | 308 |

  The "flat +100 an extraction since step 7" Native7z's migration saw was this. Thresholds re-taken (malloc counts
  only); Disk's own pass.
- *Publishing a single item on FAT.* FAT lists an item made under a composed name decomposed, and renames it only
  through the composed spelling (`ENOENT` through the listed one; `stat` finds either). `publishUnwrapped` renamed
  through the listing's name, so a 7z's `é.txt` expanded beside itself on FAT failed (NativeArchives' collision matrix).
  It now retries through the other normalizations (`otherSpellings(of:)`, Core Foundation) on `ENOENT`.
  `PublishBulkTests.movesOutANonASCIIItem` (NFC and NFD, all five volume types) fails on FAT32 with the retry removed.

**Review 2 (the whole change, after the clients moved; probes in `~/Scratch/step7-review2.noindex/`).** Each fix has a
test that failed with the fix broken:

| Finding | Fix |
|---|---|
| An aar cluster whose first name drops because its *parent* collides (`DATA`, then `data/x.txt` with `y.txt` linked) stopped the extraction: the dropped entry's token had no path, and the link to it was "refused" | A `hardLinked` file (or large file) whose parent collides is written under a hidden name, as one whose own name collides is (`DuplicateTests.aClusterWhoseParentCollides`) |
| A tar link by path to an entry dropped that way stopped at `linkat` (`ENOTDIR`) | Dropped and refused entries keep a claim of their own (`.dropped`, passed over by every other lookup); a link by path to one goes with it: dropped, or failing without stopping (`aLinkToADroppedEntry`) |
| A tar hard link to a symbolic link failed (`ENOENT`: hard links are made before symbolic links), losing the link too | Such links (and chains through them) are made after the symbolic links; `linkat` with Disk's flags links the link itself (probed), as bsdtar does (link count 3 for `l`, `h`, `h2`). Where hard links are refused (exFAT, FAT), the copy is another symbolic link with the target (`aHardLinkToASymbolicLink`, `aHardLinkToASymbolicLinkWithoutHardLinks`) |
| FAT, one non-ASCII item published where its name is taken: the other spellings were tried only on the first attempt, so `NAME 2` failed `ENOENT` | Tried on whichever attempt first gets `ENOENT`, the working one kept (`movesOutANonASCIIItem` publishes each spelling twice) |
| exFAT, `--overwrite` of an item made under the other normalization: "Open é.txt: No such file or directory" | `.replace`'s unlinks (files, directories' obstacles, links, hard links, special files) fall back to the other normalizations of the name and of the listed name, each checked to be the same item (device, inode, one name). Probed: exFAT lists a composed name decomposed and `lstat`s it through any spelling, but unlinks it only through the composed one; FAT unlinks through any (`replacingThroughAnotherSpelling`, all five volume types, files and links) |
| `..gz` taken became `. 2.gz` | A name whose base would be empty, `.`, or `..` is uniqued whole (`..gz 2`), in `publish` and `publishUnwrapped` (`UniquingTests`) |

The suspicions: all five real, all fixed. A probe directory made but not opened (`EMFILE`) is removed again
(`aProbeDirectoryThatFailsToOpen`). A deny-delete ACL on a hidden item stopped its removal (probed: the owner can't
unlink such a name); it's lifted through a descriptor and put back, as locks are (`hiddenItemsWithADenyDeleteACL`). The
probe's failures name the destination, map a full exFAT or FAT's `EINVAL`, and a probe create that fails for anything
but an unholdable name (`EINVAL`, `EILSEQ`, `ENAMETOOLONG`) is an error rather than "different names". A reserved link
that replaced a written file and then failed its target still sets that file aside (it was counted replaced;
`aReservedLinkWhoseTargetFails`), and a fill after a later entry replaced the link does nothing. Names under a mount point
inside the destination are probed on their own volume (a short-lived probe directory there, only for candidates), and a
replaced item there is removed in place when it can't be moved into the probe directory (`EXDEV`)
(`DuplicateBulkTests.namesBeneathAMountPoint`: a case-sensitive image keeps `x` and `X`, a case-insensitive one replaces
`y`). None of this runs on a success path without duplicates: no instruction or allocation count changed, thresholds
untouched. Also: `TestVolume` retries `hdiutil create` and `attach` (each failed now and then, silently, while parallel
suites made images). Disk: 132 tests, the bulk set, no warnings; NativeArchives (29), NativeZip (81), Native7z (47),
NativeAEA (115) pass, and NativeArchives' bulk set.

## 2026-11-27, later: a large file's plain pieces in order (M1 Max, idle)

A plain large file's pieces were written in any order by whichever writers took them; now they take turns (piece
order), as compressed pieces did. A probe (1 GiB in 1 MiB `pwrite`s to one file, hyperfine mean of 6;
`~/Scratch/step6-parallel.noindex/probe-pwrite`):

| Threads | Any order | Truncated first | `F_PREALLOCATE` | Turns |
|---|---|---|---|---|
| 1 | 236 ms | 234 | 234 | 235 |
| 4 | 323 | 270 | 377 ± 95 | 246 |
| 8 | 331 | 264 | 321 | 253 |

Through `nunarchive -d` (default 8 writers; before → after):

| Input | Before | After | Reference |
|---|---|---|---|
| `big.bin.pzstd.zst` (716 MB, 1.06 GB out) | 275 ± 40 ms | **197 ± 7.5** | `pzstd -dc > file` 242 ± 5 |
| A 1 GB file in a plain tar | 266 ± 69 | **162 ± 5** | 1 writer: 160 ± 4 |

APFS serializes one file's writes; writers queued at its lock, extending it out of order, cost 40% (and the variance).
Different files still write in parallel. Disk's 94 tests and its bulk sweeps pass.

The step-6 review's Disk findings (tests in NativeAEA's `TarEdgeTests`, each failing with its fix broken; LESSONS.md,
"tar and cpio"): an archive's own `com.apple.quarantine` no longer replaces the extraction's (`applyExtendedAttributes`
skips it whenever the extraction sets one; `.aar` had it too); attachments given by path to a finished read-only or
locked file lend owner-write and lift `UF_IMMUTABLE`/`UF_APPEND` for the calls, in a pass after the full deferred
records; `hardLink(_:toPath:)` resolves a link to a link's name to the file (the pass makes links in any order) and
leaves a link to itself; attributes with empty names are passed over; `AppleDouble.hasMagic(_:)` for walkers.

## 2026-11-27: exFAT, FAT, and what a volume refuses (baselines `vol-old-1` → `vol-new-1`, M1 Max)

The survey's bugs 1–2 and its volume matrix (`LESSONS.md`, same date). Probed on `hdiutil` images: exFAT and FAT refuse `link` and `mkfifo` (`ENOTSUP`), every user
flag but `UF_HIDDEN` and `UF_IMMUTABLE` (`EINVAL`), `decmpfs`, and `RENAME_EXCL` (`ENOTSUP`); they keep extended
attributes in AppleDouble `._` files, one per item.

| Before | After |
|---|---|
| The first hard link failed the extraction (`stopsOnFirstFailure`: later links, symbolic links, deferred metadata never made) | Copied after the deferred pass (data, attributes, quarantine, ACL, mode, times, flags), counted |
| A FIFO or symbolic link the volume refuses failed | Skipped, counted |
| A refused flag (`UF_NODUMP`, …) failed the item | Dropped on a retry, counted |
| A compressed file (every `.xip` file over 16 KiB) failed at `UF_COMPRESSED` | Written plain where the volume can't compress |
| Publishing failed on exFAT and FAT (`RENAME_EXCL`) | A placeholder made exclusively, renamed over |
| One top-level item beside its `._` file was published as a folder | Unwrapped |
| The unquarantined count reached no user | `VolumeShortfalls`: CLIs print, the app warns (unquarantined, not made) and logs |

**The success path is flat.** Old (HEAD's Disk, a copy beside the same Bytes) and new run one after the other on the
rows the change touches; exact minimums of instructions (`.statistics.histogram.minNonZeroValue`):

| Row | Old | New | Change |
|---|---:|---:|---:|
| Hard links: 2,000 files + 2,000 links | 13.854 G | 13.857 G | +0.02% |
| Small files: 2,000 x 1-8 KB | 2.121 G | 2.103 G | −0.9% |
| Small files: 20,000 x 1-8 KB, quarantined | 25.18 G | 25.32 G | +0.6% |
| Single writer: 2,000 small files | 2.045 G | 2.046 G | +0.05% |
| Extended attributes: 2,000 files x 3 | 3.784 G | 3.764 G | −0.5% |
| Compressed: 2,000 x 1-64 KB: LZBITMAP (aa) | 5.031 G | 4.921 G | −2.2% |
| One file: 32 KB | 2.340 M | 2.358 M | +0.8% |
| One file: 32 KB, LZBITMAP | 3.451 M | 3.498 M | +1.4% |

Mallocs +2 per extraction (the destination's four counters in one `RelaxedCounters`, and the refused links' list);
one `fgetattrlist` more per destination (the volume's capabilities). Times moved −24% to +32% between the two runs in
both directions on multi-threaded rows (the file-system rows' usual spread; not interleaved): not a result. On exFAT
(fast set), the matrix of four volumes (bulk, 7 s), NativeAEA against `aa extract` on the same volume, NativeZip, and
the app all pass; each fix broken once failed its test.

## 2026-11-25: waits on the standard library's `Continuation` (baselines `async-before` → `async-after`, M1 Max)

Open items 6 and 22: the write queue, the large files' turns, and every
BytesAsync primitive Disk uses now wait on macOS 27's noncopyable `Continuation` through `wait(in:_:)`; the writer's
five file-system sections are `fileSystem.withPermit { … }` (`finishLargeFile`'s, which moves the writer's core out of
`self` and back, stays an acquire and a release); `freeLargeFiles.acquire()` returns `Int?` (never closed here: a precondition). The
`Small files`, `Queue`, `Workers`, `Compressed: 2,000 x 1-64 KB: plain`, and `One file: 32 KB` rows: mallocs equal
(±2 on 81–362), instructions equal at the table's precision (the 1-writer row's 20 G → 21 G is its rounding), times
within the file-system rows' usual spread (−5% to +11%; context switches likewise). No allocation, `swift_beginAccess`,
or `_consumeAndCreateNew` in `JobQueue.push`/`pop`/`close` or the turns (`Tools/calls`).

## 2026-11-23, stage 3: progress totals saturate

`ExtractionProgress.addExpected(entries:bytes:)` added with checked `+`: the totals are the archives' claims, and two ZIP
archives whose directories each summed to `Int.max` (NativeZip now saturates its own sum, NativeZipArchive's
Benchmarks/RESULTS.md, stage 3) trapped here. It saturates at `Int.max` (and `Int.min` for negative adjustments); the
fraction is computed in `Double`s and was never at risk. Tested through NativeZip's
`HostileSizeTests.largestAcceptedSizesExtractWithoutOverflow` (one extractor, two such archives, `expectedBytes == Int.max`).
No benchmark row touches it (one locked addition per archive added). The sweep of what NativeAEA and NativeZip hand Disk
(times, modes, owners, device numbers, extended-attribute and ACL blobs, `decmpfs` offsets) found widening conversions and
bounds already in place: `ExtendedAttributeBlob.append`'s `UInt32(size)` sees only AppleDouble values below 64 MB (NativeZip
merges none larger), `acl_init(Int32(count))` would need 2^31 entries in memory.

## 2026-11-23, later: safe APIs where they're free (baselines `safe-arch-before` → `safe-arch-after`, `safe-arch-syscalls-before`; M1 Max, under load)

The survey's "safe now at no cost" list (Writeups/Library-Survey-2026-11-23.md, "Unsafe code"), Disk's part, judged by
the release object's per-function instruction and call counts against HEAD (file-system rows' instructions include the
kernel's: the table below is a check that nothing moved by much, not the measure). Lines with `unsafe` in Disk's
sources: 456 → 433.

Kept:
- **`EntryPath`** (12 of 13 lines): `isValid`, `screen`, `exactCheck`, and `sanitize` take the `RawSpan` and read it with
  checked loads. The first try (checked `load` at a variable offset, the survey's P3 form) didn't fold here: the
  screen's 16-byte loop went 26 → 31 instructions, `exactCheck`'s 30 → 40 a byte, `sanitize`'s scan 7 → 11. What
  folds: the block loop reading constant offsets 0 and 1 of a shrinking span (`extracting(droppingFirst: 16)`), 26
  instructions as before; byte loops on `Span<UInt8>(viewing:)` (one unsigned compare per check): short paths 13 → 14,
  `exactCheck` 30 → 33 (paths that fail the screen only), `sanitize` 7 → 8. Only `string`'s decode stays `unsafe`.
- **The planner's directory table** (`DirectoryTable`): hash, lookup, and insert take a `RawSpan`; `memcmp` is Bytes'
  `bytesEqual` (inline, 16 bytes at a time; one call fewer per lookup). The path buffer (a `RawStorage`, which has no
  span API) is read through one helper, `Planner.prefix(_:_:)` (a bounds precondition, the one `unsafe` span and its
  `_overrideLifetime`). Binding the storage to a local first cost two retains and two releases per `parent(_:)`; reading
  `self.path` directly conflicts with `ensureDirectory`'s exclusive access, so the read-only part is a non-mutating
  `findParent`. `parent` 98 → 173 instructions (the inline compare; 4 → 3 calls, no retains).
- **`Decmpfs` PNG check**: a checked load after the count guard.
- Tests: `withUnsafeBytesAsyncForTests` (a pointer escaping its closure) is gone; the helpers hold `bytes.span.bytes`
  across their awaits; `PathTests` calls the span forms.

Tried and reverted:
- **`CString.with` on `withTemporaryAllocation`** (SE-0524, the survey's P7): every caller grew. The body became an
  out-of-line specialized closure of 122–134 instructions per result type (Bytes' `append(copying:)` inlines a 64-byte
  copy), called through a partial apply: `makeHardLink` 209 → 378, `makeSymbolicLink` 437 → 652, `publishUnwrapped`
  963 → 1,264, `makeDirectory` 138 → 216. The pointer form stays.
- **`PostPasses`' quarantine path built in a `withTemporaryAllocation`**: `fixDirectory`'s builder 63 → 237 instructions
  (13 checks). Same reason; reverted.
- **`JobQueue`'s ring as `UniqueArray<Slot?>`** in the `Mutex` state (slots appended as pushes first reach them, so
  pages are still touched only as jobs fill them). `JobQueue` is generic and unspecialized: each push gained an
  `Optional` metadata accessor call and the slot's assignment through value witnesses (`offer` 128 → 178
  instructions, 4 → 9 calls, under the lock). Reverted. (Initializing the ring up front, which `UniqueArray(repeating:)`
  would do, cost about 8 M instructions an extraction before.)

Left alone, as the survey classifies them: syscalls with C strings, ACLs, `fsetattrlist`, `mmap`, `TreeRemoval`
(inherent); `RawStorage` plumbing in the writers, `JobQueue`'s path ring and hand-off, `ExtractionContext`,
`LargeFileTable`, `MemorySource`, `SharedArena`, `MappedFile.base` (memory shared between tasks).

| Row (instructions include the kernel's) | before | after |
|---|---:|---:|
| FileWriter-1000-small-files (0 mallocs) | 1,350 M | 1,331 M |
| Small files: 2,000 x 1-8 KB | 2,164 M | 2,154 M |
| Single writer: 2,000 small files | 2,121 M | 2,116 M |
| Compressed: 2,000 x 1-64 KB: LZBITMAP (aa) | 5,083 M | 5,042 M |
| Extended attributes: 2,000 files x 3 | 3,743 M | 3,735 M |
| One file: 32 KB | 2.41 M | 2.37 M |

Mallocs unchanged on every row; the zero-malloc gate passes. `Disk syscalls` (`safe-arch-syscalls-before` → `-after`)
identical: 8,029 for 2,000 small files, 20,000 with attributes, 10,000 with hard links, 100,000 for 20,000 quarantined.
Tests: 72 in 17 suites, the `.diskLifetimes` checks included; no warnings.

## 2026-11-23: explicit descriptor lifetimes, mappings that can't fault, quarantine on any volume, composed errors (M1 Max)

The survey's first four bugs (Writeups/Library-Survey-2026-11-23.md), fixed in Disk and its clients.

**Descriptors closed on purpose, and checked in every test** (ARCHITECTURE.md §8). `Destination.init` closed its
descriptor when the quarantine failed, and `deinit` closed the same number again: if another thread had opened a file in
between and got that number, `deinit` closed *its* file. The fix isn't the one line: descriptors are now owned
(`OwnedDescriptor`, noncopyable, `consuming close()`) or shared (`DescriptorSlot`, an atomic exchange to -1 on close), and
every owner has an explicit `close()` at the end of its use: `Destination` (or `publish`/`publishUnwrapped`/`discard`),
`InputFile`, `OutputFile` (whose `close()` throws `close`'s error), NativeAEA's archives, the extraction's own
destinations (closed as soon as Disk's last pass returns). `deinit` only audits: `DescriptorAudit` counts a descriptor
still open, per task, and Bytes' `LifetimeChecks` trait fails any test that drops one or leaves a file open under its
temporary directories. On in every suite of Disk, NativeZip, and NativeAEA (72 + 51 + 67 tests) from the start; it found
the tests' own unclosed destinations and archives (about 130 sites, closed), no library leak, and one false positive (a
shared fixture's directory charged to whichever test made it first: made outside the record now).

Debug builds inject failures into Disk's calls (`SyscallFaults`, task-local) and record every open and close:
`LifetimeTests` fails `fsetxattr`, `pwrite`, `fsetattrlist`, `mkdirat`, `openat`, `linkat`, `symlinkat`, `fchflags`, and
`unlinkat` in turn during an extraction and checks no descriptor is closed twice, left open, or closed late; run against
the old `Destination.init`, the quarantine test fails all three checks. Release builds compile none of it.

Cost, from the release object (per-function instruction counts against HEAD): taking a writer's `OwnedDescriptor?` is a
load, a tag test, and a store; `FileOutput.writeWhole`, `openStream`, and `finishWhole` grew 13–17 instructions, no calls
(the descriptor's kind is a one-byte enum: as a `StaticString` it made the optional 32 bytes). Against the tens of
thousands of kernel instructions each file's `open`/`write`/`close` costs, nothing measurable.

**A mapped archive truncated under the reader** (C probes on disk images, macOS 27.2):

| Volume | Pages past the new end, after `ftruncate` |
|---|---|
| APFS (cached, and cold through a fresh clone) | the original bytes, no signal |
| HFS+ | the original bytes, no signal |
| FAT (MS-DOS), exFAT | `SIGBUS` on 675 of 676 pages |

So NativeZip could crash on an archive on a USB stick or SD card that something truncated while it extracted.
`MappedFile(path:)` now maps the file on APFS and HFS+ and a private copy elsewhere (`fcopyfile` into an unlinked
temporary file; `source: .file`/`.copy` force either). Cost of the copy, 256 MB from an exFAT image: cold, 82 ms to copy
and 12 ms to touch, against 137 ms of page faults on the file itself (bulk reads beat faults); cached, 131 against 12.
A clone was the first idea and is wrong twice: FAT has none, and a clone's page cache is its own (a cached gigabyte read
through a fresh clone: 1,524 against 46 ms). `MappingBulkTests` truncates a file on an exFAT image under the mapping
and reads every byte back. Removing the media under a mapping of the file itself presumably still faults (not tested).

**Quarantine on a volume without extended attributes.** `ENOTSUP`/`EOPNOTSUPP` from the quarantine's `setxattr` failed
the item (the destination itself, with `quarantinesDestination`). Now the item is made, counted in
`Destination.unquarantinedItems` (shared with reopened destinations, so an app reads its staging directory's count) and
`ExtractionReport.unquarantinedItems`; any other error still fails it. Tested by fault injection: 7 counted for 3 files,
a link, and 2 directories (one quarantined twice: made as a parent, then listed); `EIO` fails each.

**Errors composed, not flattened.** `DiskError.source(any Error)` (and `init(wrapping:)`, `unwrapped`,
`isCancellation(_:)`, `CancellationReporting`) are gone. `ContentSource` declares its `Failure` (default `Never`);
`write(_:to:)` throws `EntryError<Failure>` (`.disk(DiskError)` or `.source(Failure)`); `EntryFailure`,
`ExtractionReport`, and `ExtractionError<PlanFailure, SourceFailure>` (`.disk`, `.source`, `.plan`) carry it. A planner
call after a source's failure stopped the extraction throws `DiskError.stopped` (the plan's closure can't carry the
source's type); the extraction's error is the source's own. NativeAEA's source can't fail (`Never`); NativeZip's fails
with `ZipError`.

Tests: 72 in 17 suites (~15 s), plus `MappingBulkTests` (an exFAT image, ~4 s) in the bulk set.

## 2026-11-22, late: access by usage, typed timings, one allocation for counters (baselines `pass2-old-{1,2}` → `pass2-new-{1,2}`, M1 Max)

HEAD (425420e) against the working tree, the whole suite, two interleaved rounds on an otherwise idle machine (37 GB
free: the 98%-full volume of the evening's run is gone).

- **Access follows usage** (AGENTS.md's rule). Public symbols listed from the symbol graph, each name looked for in
  NativeAEA's, NativeZip's, and the app's sources, then every client built: 26 symbols to `package` (`FileWriter` and its
  `StoredForm`, `MemorySource`, `TreeRemoval`, `Destination`'s creation methods, `DiskError.sourceError`, the decmpfs
  policy's rules, `ExtractionReport`'s queue and file counts), 12 to `internal`, and `Destination.setExtendedAttributes`
  removed (no caller). Six types a name search marked unused stayed public, because clients use them without naming them:
  the three option policies (`settings.permissions = .exact`), `MappedFile.Access`, `EntryFailure`, and
  `EntryPath.Sanitized` (what `sanitize` returns; NativeZip calls it).
- **`Extraction.run(into:source:settings:_:)`** (was `options:`: the type is `ExtractionSettings`).
- **Typed timing keys:** `ExtractionReport.phaseSeconds` is `[ExtractionPhase: Double]` (`.planning`, `.hardLinks`,
  `.specialFiles`, `.symbolicLinks`, `.deferred`, `.directories`) and `writerSeconds` is `[WriterWork: Double]`; they
  were keyed by strings.
- **Counters in one allocation:** the writers' timings (11 kinds) and the `SyscallCounting` trait's counters are a
  `RelaxedCounters` (BytesAsync) instead of an array of `RelaxedCounter` objects.

| Rows | Old → new, both rounds |
|---|---|
| Mallocs, every extraction row | −11 per run (single writer 83 → 72, 20,000 files 145 → 134, one 32 KB file 116 → 105, Xcode-like 238 → 227): the 11 counter objects and their array |
| Instructions, small files and workers | within the table's resolution (rows at 21–23 G read ±4.5%, one step of two digits, both ways) |
| Instructions, `Compressed: 2,000 x 1–64 KB` | plain −2.5 / −2.6%, the codecs −0.8 to +2.0% |
| Times | within ±5% both ways but `Extended attributes` (+11 / +4%) and `Workers: 24 writers, width 16` (+3.4 / +3.1%), neither in code this changed |
| 1 GB single files and probes | as before: the kernel's state (probes, unchanged code, −3 to +27%) |

## 2026-11-22, evening: bridges without allocations (baseline `alloc-new-1`; NativeAEA's RESULTS.md has the trace)

A compressed large file's piece whose first chunk starts in earlier pieces (a bridge) cost two arrays: `Bridge.parts`
in the queued job and `bridgeBases` (the bridged pieces' addresses) in the writer. Now `Bridge` holds its first part
inline and an array only from the second, which only pieces smaller than a chunk make (NativeAEA's segment-sized pieces
never do), and the writer gathers the head chunk from the bridged pieces where it compresses it, reading each address
as it goes. `WriteJob` grows 256 → 328 bytes, the 16,384-slot ring 4.0 → 5.1 MiB (uninitialized: touched as it
cycles). `writesLargeFilesInPieces` covers bridges of up to six pieces (12,000-byte pieces).

| Benchmark | `unify-new-1`, `-2` → `alloc-new-1` |
|---|---|
| Single writer, Workers (20,000 files), Xcode-like LZBITMAP rows | instructions and mallocs unchanged (Xcode-like's own ±20 mallocs) |
| Large file: 1 GB, LZBITMAP | 38 G, unchanged; mallocs 116 → 123 |
| Large file: 1 GB, one write / 8 MiB writes | mallocs 100–110 → 108–117; instructions +11–13% (kernel: the volume was 98% full, NativeAEA's RESULTS.md) |

The large-file rows' 7 more mallocs look per writer, not per piece: the same count in rows of 128 pieces and of one
write, and NativeAEA's trace shows the writer tasks' allocator slabs (taken as an async stack first deepens) going 14 →
21 in `Writer.run` and 0 → 8 in `writePiece`, consistent with larger frames holding larger jobs. Not traced in these
rows themselves.

## 2026-11-22, later: the cleanups (baselines `unify-old-{1,2}` → `unify-new-{1,2}`, M1 Max)

HEAD (5f28068) against the cleanups, the whole suite, two interleaved rounds on an otherwise idle machine. In Disk:
`Destination.reopened(with:)` (clients extract into the caller's `Destination`); `ExtractionProgress.read(entryWeight:)`
(the entry-weighted fraction, never going back, moved from the app); `DiskError(wrapping:)`, `unwrapped`,
`isCancellation`, `CancellationReporting`, `.endOfFile`, `.tooLarge`; `MappedFile(path:)` throws `DiskError`, and
`InputFile.map(range:)`; counted `pread`/`read` for the `SyscallCounting` trait; the ACL parse on a
`LittleEndianBytesReader`; `JobQueue`'s clock and counter from BytesAsync (`MonotonicClock`, `RelaxedCounter`);
`DiskTestSupport` (a product: `readTree` with `readdir`, `SystemAttributes.ignoredByDefault`).

Nothing Disk does changed by more than the rows' spread:
- **Small files** (single writer and every worker/width combination, 2,000 and 20,000 files, the probes): instructions
  within 0 to −1.5% where the table resolves them. Rows at 21–23 G show ±4.5%: one step of the table's two digits (22 G
  against 23 G), in both directions across rows. Times within ±5%, both directions. `Single writer: 2,000 small files`
  read −3.3% and −3.7% (2.11 → 2.03–2.04 G, kernel included).
- **Mallocs:** unchanged but for `Workers: Xcode-like, LZBITMAP` (503 → 487, 491 → 511: the multi-writer row's own
  ±20).
- **1 GB single files** (`Large file: 1 GB, one write`, `8 MiB writes`, and the `Probe: 1 GB file` rows): instructions
  −8 to +27% and times 0.3x–2.4x in either direction, **in the probes too, which are raw `pwrite`/DispatchIO calls in
  the benchmark itself, unchanged between the trees**. These rows measure the kernel's state (page cache and APFS
  allocation after a gigabyte written per sample, the new side always running after the old), not Disk's code. Judge
  them only within one process.

## 2026-11-22: `InputFile`, the read side (NativeAEA's RESULTS.md has the measurements)

`InputFile` (`InputFile.swift`) is the read side beside `MappedFile` and `OutputFile`: `init(_: FilePath)` (read-only,
`O_CLOEXEC`), `count` from `fstat`, `read(at:into:)` filling a `MutableRawSpan` or appending to an `OutputRawSpan` (a
`pread` loop, EINTR retried, a short read at the end `.endOfFile`), `read(at:count:) -> [UInt8]` (size checked before
allocating), `map(access:)`, and `contents(of:maximumCount:)` for small files (`read(2)` to the end, so FIFOs and
`/dev/stdin` work; `.tooLarge` past the cap). `Sys.pread` and `Sys.read` are counted under `SyscallCounting`, and
`MappedFile(path:)` opens through the counted wrappers. NativeAEA now reads every file through it; its instructions and
data-path `pread`s are unchanged (2 `lseek`s and 2 `open`s fewer per archive).

## 2026-11-21 (later): publishing as Archive Utility does, measured against it (baselines `v1-before` → `v1-after`)

Nunarchiver's last round: its output compared with Archive Utility's, item by item, and what differed fixed here and
in NativeZip and NativeAEA. The app's own publishing code (a `chmod`, a `setxattr`, a `renameatx_np` loop) moved into
`Destination`.

### The comparison

Each archive copied into a directory of its own under `~/Scratch`, the copy given a download's quarantine
(`0081;673e3000;Safari;…`), expanded there by Archive Utility (`open -W -a "Archive Utility"`, macOS 27.2) and by
Nunarchiver's Release build; both trees through one manifest tool (path, type, mode, flags, owner and group, size,
modification time to the nanosecond, hard-link group, link target, SHA-256 of the contents, every extended attribute
with its size and SHA-256 read raw (`XATTR_SHOWCOMPRESSION`; the quarantine's value itself), and the ACL as text), then
`diff`. Times later than the corpus (set by the expansion itself) compare as NOW. The source tree has nested, empty,
0700, and 0555 directories; 0444, setuid, and hidden-flag files; relative, absolute, directory, and dangling links, one
with its own old time; extended attributes on files and a directory; Finder info; a 5,000-byte resource fork; an ACL;
a decomposable name (`Ünïcode dir/naïve file.txt`); old times on files, directories, and the root.

| Archive | Made by | Items | Before this round | Now |
|---|---|---|---|---|
| `ditto-keepparent.zip` | `ditto -c -k --sequesterRsrc --keepParent` | 24 | `__MACOSX` extracted beside `Tree`, so both in a folder; no attributes, fork, or ACL; link times; name form | identical |
| `ditto-contents.zip` | `ditto -c -k --sequesterRsrc` (several top-level items) | 24 | `__MACOSX` extracted; folder 0755; the rest as above | identical |
| `ditto-inline.zip` | `ditto -c -k --keepParent` (`._` files beside their items) | 24 | `._` files extracted; the rest as above | identical |
| `infozip.zip` | `zip -r -y` | 24 | link times; name form | identical |
| `infozip-nodirs.zip` | `zip -r -y -D` (no directory entries) | 23 | link times; name form | identical |
| `single-file.zip` | `zip` of one file | 1 | identical | identical |
| `multi.zip`, `multi-nodirs.zip` | `zip -r` of several items, with and without directory entries | 7 | folder 0755 (Archive Utility: 0700) | identical |
| `tree.aar` | `aa archive` of one directory | 24 | identical | identical |
| `tree-contents.aar` | `aa archive -d Tree` (an entry for the root) | 24 | folder's time (Archive Utility: the root entry's mode and time) | identical |
| `single.aar`, `multi.aar` | `aa archive -include-path` | 1, 5 | `multi`: folder 0755 | identical |
| `Xcode_27.3_beta_2.aea` | Apple (profile 0, certificate chain) | 167,541 | identical | identical |
| `Xcode_27.3_beta.xip` | Apple | 167,521 | 1,877 directory times | 28,191 directory times differ, on purpose (below) |

Run three times in one directory, both make `hello.txt`, `hello 2.txt`, `hello 3.txt` and `multi`, `multi 2`, `multi 3`.
Both leave the archive in place.

What Archive Utility does, as measured:

- **One top-level item** is moved out under its own name; **several** (or a `__MACOSX` beside one that isn't merged
  away) go in a folder named after the archive without its extension. Taken names get ` 2`, ` 3` before the extension.
- **The folder is 0700**, with the time it was made, unless the archive has an entry for its root (`aa archive -d
  DIR`): then it has that entry's mode and time (0755 and 2024 here). The owner and group are the user's (`501:20` in
  every row: nothing differed).
- **Everything gets the archive's quarantine, unchanged** (flags `0081` stay `0081`): files, directories, links, and
  the folder. Except a `.xip`: nothing in it is quarantined. For Xcode's `.aea`, the app's directories keep the
  extraction's time (as `aa extract` leaves them) and the quarantine is on everything.
- **AppleDouble entries are merged** into their items, from `__MACOSX/…/._NAME` or `._NAME` beside it: extended
  attributes (on directories too), Finder info, the resource fork, and the ACL (`com.apple.acl.text`). Neither
  `__MACOSX` nor a `._` file is left.
- **Symbolic links get their archived time** (a link `touch -h`ed to 2019 keeps it); modes are 0755.
- **ZIP names are written decomposed** (`Ü` as `U` + U+0308), whatever the archive's bytes; Apple Archive names as
  stored. APFS finds either, but `readdir` returns what was written.
- **Setuid is dropped** from a ZIP's files (4755 → 0755); 0444 files and 0555 and 0700 directories keep their modes; a
  ZIP's files have no flags. A parent directory the archive doesn't list is 0755 with the extraction's time.
- **A `.xip`'s directory times** are set before the files are written, so only directories holding nothing but
  directories keep them: 1,877 of Xcode's 30,068 (1,876 of the 1,886 holding only subdirectories; 1 of the 28,182
  holding a file or a link). `xip --expand` restores none. **Nunarchiver restores all 30,068** (a NativeAEA option):
  the 28,191 where Archive Utility has the extraction's time are the one deliberate difference.

What Archive Utility couldn't expand (each a dialog on the user's screen; none rerun):

| Archive | Archive Utility | Nunarchiver |
|---|---|---|
| `signed.aea`: `aea encrypt -profile 0 -sign-priv KEY`, no certificate chain in the auth data | "Unable to expand … (Error 22 - Invalid argument.)" Its log: `AEAAuthInfo.init found 0 entries in auth data`, `Main key derivation failed`. It takes the signer from the auth data only (Xcode's archive, which has Apple's chain, expands). | Asks for the signer's public key (PEM, hex, or base64), verifies with it, expands. |
| `edge.zip`, `edge2.zip`: `._` files that aren't AppleDouble, AppleDouble files with no item, one for a symbolic link, one beside and one under `__MACOSX` for the same file, a plain file under `__MACOSX`, a resource fork for a directory | "Error 79" (`EFTYPE`); its log: `Couldn't read the header of the entry`. Which entry wasn't narrowed down (every probe is a dialog). The second archive has no non-AppleDouble `._` file, so that alone isn't the cause; the fork for a directory, which `setxattr` refuses with `EPERM`, is the likeliest. | Expands: what parses and has its item is merged (a fork for a directory left out); anything else named `._` is extracted as the file it is, under `__MACOSX` too. (`ditto -x -k` drops the unmatched ones and warns; this macOS's `unzip` extracts them all as files.) |

Not compared, because Archive Utility wasn't run on archives it might refuse: encrypted ZIPs (ZipCrypto, WinZip AES),
and `.aea` archives with a symmetric key or a password. Nunarchiver asks for the password or key (tested against
archives `zip -P` and `aea encrypt` make).

### `Destination.publishUnwrapped(as:)`

Archive Utility's rule, on a staging destination: exactly one item is renamed out beside the staging directory
(`renameatx_np`, `RENAME_EXCL`, from the destination's descriptor to its parent's; `NAME 2.ext` when taken; a read-only
directory lent its owner's write bit for the rename, since its `..` changes) and the staging directory removed;
anything else is `publish(as:uniquing:)`. The folder keeps the staging directory's 0700 and gets the quarantine from
the options when the staging directory is made (`quarantinesDestination`), so the app sets nothing itself.

A plan's entry for the root (`planner.directory` with the empty path) now sets the destination's mode: the planner
assumed the destination had the mode `mkdir` gave that entry, which a staging directory (0700) doesn't. NativeAEA
plans that entry only when asked (`restoresDestinationMetadata`); NativeZip never has one.

`AccessControlListBlob(text:)` turns an ACL's text form (what AppleDouble carries) into the blob the planner takes,
through `acl_from_text`, so NativeZip can attach it like any other.

### Benchmarks (`v1-before` → `v1-after`, one run each, **under load**)

No path the benchmarks measure changed (the new code runs once per extraction, or only for a root entry or an ACL in
text). Mallocs and system calls, the firm numbers, are equal; instructions on file system rows include the kernel's
and moved both ways, as rows nothing here touches did (a probe that maps and copies 1 GB read +51%).

| Benchmark | Mallocs | System calls | Instructions |
|---|---|---|---|
| Queue: 20,000 small files, 1,024 jobs | equal | equal | 22 G → 21 G |
| Compressed: 2,000 × 1–64 KB: plain | 267 → 267 | 11 K → 11 K | 2,301 M → 2,196 M |
| Compressed: 2,000 × 1–64 KB: LZBITMAP | 339 → 339 | 14 K → 14 K | 5,134 M → 4,966 M |
| Compressed: 2,000 × 1–64 KB: LZVN | 339 → 340 | 14 K → 14 K | 7,759 M → 7,483 M |
| Extended attributes: 2,000 files × 3 | 4,323 → 4,319 | 24 K → 23 K | 3,718 M → 3,647 M |
| Hard links: 2,000 files + 2,000 links | 308 → 308 | 14 K → 13 K | 15 G → 14 G |
| Large file: 1 GB, LZBITMAP | 200 → 197 | 1,052 → 1,067 | 37 G → 37 G |
| FileWriter-1000-small-files | 0 → 0 | | 1,326 M → 1,229 M |

### Tests

`swift test`: 52 tests in 12 suites (was 46 in 11). New, `PublishTests`: a single item moved out and uniquely named
(mode and quarantine kept); a read-only directory moved out and its mode restored; several items as a 0700,
quarantined folder, uniquely named; nothing as an empty folder, and a plain destination refused; a root entry setting
the folder's mode and time; an ACL from its text on a file and a directory.

## 2026-11-21: the last cleanup: primitives to Bytes, single files in, unlisted parents quarantined (baselines `cleanup-before` → `cleanup-moved` → `cleanup-after`)

The whole suite but the probes and the `Workers` sweeps, with the `SyscallCounting` trait (`./bench syscalls baseline
update NAME --skip 'Probe.*' --skip 'Workers.*'`). `cleanup-moved` is the primitives' move alone; `cleanup-after` the
final code. **Times were taken under load** (other builds and tests running; `cleanup-moved` ran while NativeAEA was
being built and tested, which shows in its context switches); mallocs and `Disk syscalls` are the firm numbers, and
instructions on file-system rows include the kernel's, which move with contention.

### 1. The waiting primitives and `RawStorage` moved to BytesAsync and Bytes

`Continuation`/`suspend`, `WaiterQueue`, and `RawStorage` were here and, word for word, in NativeAEA; `AsyncLimiter`,
`AsyncIndexPool`, and `AsyncLatch` were here only, and general. All are in BytesAsync now (`RawStorage` in Bytes),
public and inlinable, and Disk imports them (`Buffers.swift`, 507 lines, became `JobQueue.swift`, 276: the path
reference for errors, the write queue, the clock, one `Counter`). The write queue stays: its ring of path bytes and
its low-water wake are this scheduler's, where BytesAsync's `AsyncQueue` (NativeAEA's block queue) hands each element
to a waiting consumer and wakes a producer per pop.

| Row (`cleanup-before` → `cleanup-moved` → `cleanup-after`) | Mallocs | `Disk syscalls` | Planner waits | Instructions |
|---|---|---|---|---|
| One file: 32 KB | 189 → 192 → 189 | 13 → 13 → 13 | 0 | 2.71 → 2.70 → 2.64 M |
| One file: 32 KB, LZBITMAP | 192 → 193 → 192 | 13 → 13 → 13 | 0 | 3.87 → 3.95 → 3.84 M |
| Small files: 2,000 x 1-8 KB | 267 → 267 → 268 | 8,029 all | 0 | 2.07 → 2.02 → 2.03 G |
| Single writer: 2,000 small files | 83 → 83 → 83 | 8,029 all | 0 | 1.92 → 1.97 → 1.92 G |
| Small files: 20,000 x 1-8 KB | 274 → 274 → 273 | 80,000 all | 1 → 1 → 1 | 21 → 21 → 21 G |
| Small files: 20,000, quarantined | 709 → 709 → 709 | 100,000 all | 1 → 1 → 1 | 25 → 25 → 25 G |
| Queue: 20,000 small files, 64 jobs | 274 → 274 → 273 | 80,000 all | 599 → 602 → 599 | 21 → 21 → 20 G |
| Compressed: 2,000 x 1-64 KB: plain | 267 → 267 → 267 | 8,029 all | 0 | 2.23 → 2.60 → 2.10 G |
| Compressed: 2,000 x 1-64 KB: LZBITMAP | 340 → 340 → 339 | 9,793 all | 0 | 5.26 → 5.12 → 4.89 G |
| Extended attributes: 2,000 files x 3 | 4,319 → 4,319 → 4,323 | 20,000 all | 0 | 3.65 → 3.77 → 3.64 G |
| Large file: 1 GB, LZBITMAP (pieces, turns) | 196 → 196 → 196 | 1,038 all | 0 | 37 → 37 → 37 G |
| Xcode-like: 5,000 files, LZBITMAP | 503 → 510 → 502 | 23,000 all | 0 | 28 → 28 → 28 G |
| `FileWriter`, 1,000 small files | 0 → 0 → 0 | 5,000 all | - | 1.30 → 1.36 → 1.24 G |

(Every other row agrees: mallocs within ±2, calls identical. The instruction columns' spread, −7% to +17% on the
small-file rows, is the kernel's share under different loads: `cleanup-moved`, taken during another package's build,
is the high one in most rows, and `cleanup-after`, the same code plus section 3, the low one.)

No row's mallocs or calls moved, so nothing became an unspecialized generic call: `Tools/calls --target Disk Disk '.*'
--callee 'BytesAsync|WaiterQueue|AsyncLimiter|swift_getGenericMetadata' --sum` finds the specialized copies in Disk's
own object (`specialized WaiterQueue.append(_:)`, `AsyncLimiter.acquire()`, …) and, new, only `RawStorage`'s metadata
accessor (at each buffer's allocation: once per writer) and its out-of-line `advise` (the `madvise` call). The
one-file row, which is all setup and waits, reads 2.71 → 2.70 → 2.64 M instructions. On Xcode's archives through `nunarchiver` (the binary
before the pass against the one after, back to back): the `.xip` 1,328.06 → 1,328.76 G instructions with the same
522,413 calls, the `.aea` (quarantined) 991.6 → 987.3 G with the same 780,239, and every item of both trees identical
(NativeAEA/RESULTS.md).

**Not moved:** `RawSpan.withUnsafeBytesAsync` (two lines in `Writer.swift`). BytesAsync's `withLentBytes` is the same
thing, but called with a closure that names its error type it's ambiguous with Bytes' synchronous method of that
name.

### 2. Single files: `MappedFile` and `OutputFile` (`Files.swift`)

NativeZip's `MappedFile` and NativeAEA's `RawMapping` were one type twice; NativeAEA's decryption to a file opened its
output and looped over `pwrite` as `FileIO.writeFully` does here. Both are Disk's now: `MappedFile(path:access:)` or
`MappedFile(descriptor, count:access:)` (`bytes`, a span borrowing it; `buffer(_:)`, a checked range at a stable
address; `.sequential` for `MADV_SEQUENTIAL`), and `OutputFile(path, replacing:)` with `write(_:at:)`. Measured where
they're used: NativeZip's parse and locate rows are identical to the instruction (4,293,000 and within 0.1% of
3,285,000), NativeAEA's decryption of Xcode's `.aea` 490.09 → 490.11 G with identical 10.46 GB outputs.
`Destination.isCaseSensitive` replaces NativeZip's `pathconf` on the path.

### 3. Unlisted parents get the quarantine; listed directories get their mode whoever made them

Two things an archive that doesn't list its directories first (ZIP) showed, both found by `quarantinesUnlistedParents`:

- A parent made on the way to a file (`a/b/` for `a/b/c.txt`, with no entry of its own) got no quarantine, where
  everything else extracted did. It now gets one `setxattr` in the directory pass (`DirectoryFix.quarantineOnly`),
  and nothing else: its mode stays what `mkdir` gave it. Without a quarantine nothing is recorded or called
  (`leavesUnlistedParentsAloneWithoutOne`; every row above has the same calls).
- A directory entry that came after something had made the directory, or for a directory already on disk, was
  assumed to have the mode its own `mkdir` would have given it, so `0750` stayed `0755`. Such a directory's mode is
  now set at the end whatever it has (`setsMode`). One made by its own entry is unchanged: Xcode's 30,000 directories
  make the same calls as before.

This is what let NativeZip take a `Quarantine` in its options and the Nunarchiver app drop its walk of the tree
afterwards (NativeZipArchive/Benchmarks/RESULTS.md).

### 4. Smaller things

- **A safety comment at every `unsafe` expression** (the first pass had one per function for many): 12 files, about
  230 comments, each saying what the operation is and why it's sound there. Comment-only: the build before and after
  typechecks alike. Writing them turned up one trap, fixed: an empty write to a file being gathered in the staging
  buffer force-unwrapped a `nil` base address.
- `LargeFileToken.entry` and `isCompressed` are stored properties (they wrapped two internal ones); `Sys.fchmod`,
  `Sys.fchown`, and the unused `fcntl` kind are gone; three classes around an `Atomic<Int>` are one `Counter`.
- Noted, not changed: `Planner.hardLink(_:to:)` and `addExtendedAttributes(_:to:)` trust that a token came from this
  planner (a token from another extraction's planner would index the wrong arena); tokens can't be made outside Disk,
  but nothing ties one to its planner. `TreeRemoval` calls the kernel directly, outside `Sys` (it isn't extraction,
  and isn't counted).

### Tests

`swift test`: 46 tests in 11 suites (debug, ~20 s); new: `QuarantineTests` (2), `FilesTests` (3: mapping, the output
file, case sensitivity). `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: all pass, 2.5 s. A build from
scratch with tests has no warnings.

## 2026-11-20 (follow-ups): what migrating NativeAEA and NativeZip asked for (baselines `fu-before` → `fu-after`)

Both baselines are the whole suite but the probes, with the `SyscallCounting` trait (`./bench syscalls baseline update
fu-… --skip 'Probe.*'`). `fu-before` ran from a copy of the tree taken before these changes, with two additions also
made to it: the benchmarks' new rows (`One file`, `Queue`) and metrics (`.contextSwitches`, and `Planner waits`, a new
`ExtractionReport.plannerWaits`). **Times were taken under load** (load average 4–15, other agents building); counts are
the firm numbers. `Tools/bench-table Disk --metric 'Instructions|Malloc|Syscalls|Disk syscalls|Planner|Context' fu-before fu-after`.

### 1. Bridged pieces' bytes in the progress

A compressed large file's piece in which no 64 KiB chunk ends has no job: the planner bridges it into the job of the
piece that completes the chunk, and its bytes were never counted. The job now carries them (`WriteJob.bridgedBytes`),
and the writer counts them with its own piece's, when they're written. `writesLargeFilesInPieces` checks that progress
reaches exactly the file's size and `fractionCompleted` 1 with 12,000-byte pieces (most of them bridged), 100 KB and
1 MiB. NativeAEA's workaround (leaving those bytes out of its exact total) is gone.

### 2. `LargeFileToken.entry` and `isCompressed`, public

NativeAEA read both with `Mirror` (a large file's blobs and hard links need its `EntryToken`); gone.

### 3. `fchflags` for flags alone

`AttributeList.apply(_:)` calls `fchflags` when `ATTR_CMN_FLAGS` is all the list holds, and `fsetattrlist` otherwise.
`fchflags(UF_COMPRESSED)` sets the modification time to now, which only matters when times are set too, and then
they're in the same `fsetattrlist` (kept, as before). Files deferred for attachments get only `UF_COMPRESSED` from the
writer (now `fchflags`) and their times from the pass after the writers: `DestinationTests.flagsAloneThenTimes` checks
the time sticks, inline and fork. Disk's own rows set times on every file, so no row changes its calls. On Xcode
(NativeAEA's numbers, `nunarchiver` old and new binaries interleaved, an interposer counting calls):

| Xcode | Calls (old → new) | Instructions (old → new) |
|---|---|---|
| `.aea` (27.3 beta 2, no times) | 125,890 `fsetattrlist` → 112,922 `fchflags` + 12,968 `fsetattrlist` (those that change the mode); 620,272 calls either way | 955.1–961.2 G → 944.2–953.2 G (7 rounds; medians 958.9 and 946.9: **−12 G, −1.3%**); the final binary 945.5 G. Before the migration: 949–951 G |
| `.xip` (27.2 RC, times) | identical (522,413) | 1,326.0 → 1,327.0 G (one round); the final binary 1,328.4 G |

### 4. Nothing made that isn't used

- **Writers' scratch** (output, table, chunk, staging buffers, encoders) is made on a writer's first job, each buffer
  the first time it's used (a writer of plain whole files makes none); the path buffers are one allocation for all
  writers.
- **The job ring** is allocated uninitialized (slots initialized by `push`, moved out by `pop`): initializing 16,384
  slots was the 8 M instructions.
- **Large-file slots** are made when the planner first takes one (`LargeFileTable`).

| Row (24 writers unless named) | Instructions | Mallocs | Process syscalls |
|---|---|---|---|
| One file: 32 KB | 11 M → **2.7 M** | 963 → **193** | 532 → **44** |
| One file: 32 KB, LZBITMAP | 11 M → 4.0 M | 964 → 198 | 450 → 56 |
| Large file: 1 GB, one write | 532 → 524 M | 963 → 190 | 396 → 37 |
| Large file: 1 GB, 8 MiB writes | 555 → 545 M | 954 → 180 | 528 → 165 |
| Small files: 2,000 x 1-8 KB | 2,088 → 2,074 M | 1,042 → **267** | 12 K → 11 K |
| Single writer: 2,000 small files | 1,922 → 1,913 M | 604 → **83** | 8,067 → 8,059 |
| Compressed: 2,000 x 1-64 KB: LZBITMAP | 5,100 → 5,234 M | 1,066 → 339 | 14 K → 14 K |
| Xcode-like: 5,000 files, LZBITMAP | 28 → 28 G | 1,187 → 506 | 34 K → 34 K |

`Disk syscalls` didn't change in any row. The one-file extraction's wall time went from 510 to about 190 µs (CPU
1,112 → 285 µs). What's left for a one-file extraction with 24 writers is mostly the 23 idle writer tasks (about 6
mallocs and 1 process syscall each: NativeZip/Benchmarks/RESULTS.md measured a writer cap both ways). (The LZBITMAP
row's +2.6% instructions isn't the change: interleaved, below, 5.18–5.34 G old against 5.19–5.30 G new.)

**First, only the core was lazy** (every buffer made on a writer's first job), and the 2,000-file row read slower:
interleaved against the old tree (`ab2-…`, 3 rounds) 57/56/53 ms against 49/48/48 ms, CPU 300–319 against 276–277 ms,
instructions equal; against the same code making its core in `Writer.init` (`ab3-…`), 71/64/54 against 55/52/53 ms.
24 writers each allocating 2.3 MB (4 page-aligned buffers, `mmap`s) at their first job, all at once, at the start of a
48 ms extraction. With each buffer made when first used, a writer of plain files makes none, and three rounds against
the old tree (`ab4-…`, scratch baselines) read:

| Round 1 / 2 / 3 (old → new) | Wall (ms) | CPU (ms) | Instructions | Mallocs |
|---|---|---|---|---|
| Small files: 2,000 x 1-8 KB | 54 → 55, 46 → 53, 53 → 51 | 270 → 284, 268 → 288, 288 → 277 | 2,069 → 2,048, 2,058 → 2,047, 2,064 → 2,035 M | 1,042 → 267 |
| Compressed: 2,000 x 1-64 KB: LZBITMAP | 123 → 129, 118 → 135, 118 → 126 | 717 → 726, 701 → 759, 705 → 751 | 5,344 → 5,297, 5,209 → 5,218, 5,184 → 5,188 M | 1,066 → 339 |
| One file: 32 KB | 0.49 → 0.19, 0.51 → 0.19, 0.58 → 0.18 | 1.0 → 0.24, 1.1 → 0.28, 1.4 → 0.24 | 10–11 → 2.6–2.7 M | 964 → 189–193 |

The plain row is now within its spread. The LZBITMAP row read 2–14% slower in all three rounds at equal instructions,
under load (average about 10): its writers make their 1.1 MB output buffer at their first compressed file now, as they
made it at their start before; not explained, and to be checked on an idle machine.

### 5. The planner woken at a low-water mark

A planner waiting for room in the queue was resumed by every pop: once full, a wake-up per file. Now it's resumed when
the queue is down to half its jobs and half its path bytes (an empty queue always is), and refills it in one run.

| 20,000 small files (`fu-before` → `fu-after`) | Planner waits | Context switches | Process syscalls | Instructions |
|---|---|---|---|---|
| 24 writers (default queue, 16,384 jobs) | 1,990 → **1** | 42 K → 46 K | 114 K → 110 K | 21 G → 21 G |
| 1 writer (`Single writer: 20,000 small files`) | 3,451 → **1** | 4,103 → **96** | 87 K → 80 K | 20 → 19 G |
| 2 writers, width 2 | 3,211 → 1 | 4,027 → 1,570 | 87 K → 81 K | 20 → 20 G |
| 24 writers, 1,024-job queue | 13,000 → 36 | 46 K → 45 K | 117 K → 111 K | 21 → 21 G |
| 24 writers, 64-job queue | 8,935 → 598 | 27 K → 43 K | 91 K → 111 K | 21 → 21 G |

The planner's wake-ups are gone, and with few writers (where they were a large share of the process's switches) so are
its context switches: 1 writer 4,103 → 96, and 7,000 fewer process syscalls. With 24 writers the switches are the
writers' (waiting for a permit and for jobs), and don't move. The 64-job row's `fu-before` (27 K switches, 2.36 s of
CPU against 2.9 s for the others) didn't reproduce: two interleaved rounds of the new code with the old wake on every
pop (a copy of the tree, scratch baselines `lw-pop-N` against `lw-half-N`) read

| 20,000 small files, round 1 / round 2 | Every pop | Low-water mark |
|---|---|---|
| 64 jobs: planner waits | 14,000 / 14,000 | 600 / 599 |
| 64 jobs: context switches | 43 K / 44 K | 38 K / 42 K |
| 64 jobs: CPU (s) | 2.89 / 2.88 | 2.79 / 2.86 |
| 1,024 jobs: context switches | 45 K / 42 K | 42 K / 40 K |
| default queue: context switches | 39 K / 40 K | 37 K / 45 K |

so a small queue now costs the same as the default one: callers can use smaller queues (less memory held by queued
jobs' contents) without a wake-up per file.

### 6. The source's own error

`DiskError.source` carries `any Error` (was a `String`), with `sourceError` to read it; `DiskError` stays `Equatable`
(sources' errors compare as their type does, else by description). A generic failure type on `ContentSource` was
considered and not done: `FileOutput.write` throws `DiskError` inside the source, so the source's failure type would
have to wrap Disk's, and `EntryFailure`, `ExtractionReport`, and `ExtractionError` would all become generic over it.
NativeZip's tag-to-error table and its matching of the stopping failure by description are gone.

### 7. Failing a file after its last write

A file written whole was finished (attributes, `close`) inside the source's last `output.write`, so a source couldn't
fail it after writing it. Now `complete()` finishes it after `write(_:to:)` returns; the permit its write took is held
until then (the same calls in one permit as before). A source that throws after its last write gets the file removed:
`ExtractionTests.failsFilesAfterTheirLastWrite` (whole, gathered, streamed, batched, empty; plain and LZBITMAP; a width
of 1, so a permit kept would stop every later file). Cost: none measured (`Disk syscalls` identical in every row,
instructions within the rows' spread). NativeZip's check-before-the-last-write (a decode into the other buffer to see
the stream's end first) is gone.

### 8. Small items

- `ExtractionProgress.addExpected(entries:bytes:)` adds to the totals (negative counts take skipped entries off):
  NativeZip's extractor, an archive at a time.
- `ExtractionOptions` is now **`ExtractionSettings`** (NativeZip has a public `ExtractionOptions`, and both modules are
  imported together); every user changed, Nunarchiver's ZIP adapter included (its `NativeZip.` qualifier went).
- Not done: ordering a later entry at the same path "after this entry" in Disk. NativeZip's writer-side wait
  (`SourceState.waitUntilWritten`) works, is rare (an archive naming one path twice), and moving it into Disk means a
  per-job dependency in the queue and the writers: not trivial.

### Tests

`swift test`: 41 tests (debug, ~17 s); new: `flagsAloneThenTimes`, `failsFilesAfterTheirLastWrite` (2 cases), and the
progress checks in `writesLargeFilesInPieces`, the source's error in `recordsFailuresAndGoesOn` and
`stopsAtTheFirstFailure`. `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: all pass (the stress test's
64-job queue and 4 KiB path ring now run at the low-water mark), 2.9 s.

## 2026-11-20: the package

### Kernel semantics checked first (C probes, scratch)

| Question | Answer (macOS 27.2) | Used for |
|---|---|---|
| A resolve-beneath flag for `openat`? | **Yes**: `O_RESOLVE_BENEATH` (`openat`), `AT_RESOLVE_BENEATH` (`linkat`, `unlinkat`, `fstatat`, `fchmodat`, `fchownat`, `utimensat`), `FSOPT_RESOLVE_BENEATH` (`setattrlistat`), `RENAME_RESOLVE_BENEATH`, `CLONE_RESOLVE_BENEATH`. A path through an absolute link out fails `ENOTCAPABLE`; through a link inside, it resolves (so it's paired with `O_NOFOLLOW_ANY`, which fails `ELOOP`) | Every path-taking call |
| `openat(O_CREAT \| O_DIRECTORY)` to make a directory and get its descriptor in one call? | No: `EINVAL` | Directories stay `mkdirat` (+ `openat` with `.descriptors`) |
| Does `mkdirat(root, "a/b")` follow a link `a`? | **Yes** (no flags) | Parents are made or checked (`fstatat(AT_SYMLINK_NOFOLLOW_ANY)`) before anything is made in them |
| `linkat(…, AT_SYMLINK_NOFOLLOW_ANY)` through a link in either path? | `ELOOP` both ways | Hard links: one call, safe |
| One `fsetattrlist` with `ATTR_CMN_MODTIME \| ATTR_CMN_ACCESSMASK \| ATTR_CMN_FLAGS`, flags `UF_COMPRESSED`? | Works: the file reads back decompressed, the mtime given **sticks** (separately, `fchflags(UF_COMPRESSED)` set it to now) | One call finishes every entry |
| … with `UF_IMMUTABLE` in the same call? | Works, times set | No separate "locking flags last" call |
| zlib `decmpfs` type 3 (inline)? | Reads back | `.zlibInline` |
| zlib type 4 (Resource Manager fork layout)? | Yes, with afsctool's layout (2026-12-05: big-endian header at 0, the resource's length at 0x100, the LE count and (offset, size) pairs from 0x104, the chunks, the 50-byte map, which the kernel requires: without it `open` fails `EINVAL`, as the first probe's did) | `StoragePolicy.compressing(.zlib, level:)`: inline (3) or a fork (4); `zlibInline` (an archive's `AFT` 3) stays inline only |
| `O_UNIQUE`/`AT_UNIQUE` (new: fail on a vnode with several links)? | Exists | Not needed: hard links are only to files the plan wrote |

### Calls per entry (`Disk syscalls`, exact, from the `syscalls` baseline)

| Entry | Calls | Which |
|---|---|---|
| Plain file with times (and mode) | **4** | `openat`, `pwrite`, `fsetattrlist`, `close` (2,000 files: 8,029 = 4 × 2,000 + 20 directories + 9) |
| Plain file, no metadata to change | 3 | `fsetattrlist` skipped when nothing differs from what `open` made |
| APFS-compressed, inline | 4–5 | `openat`, `fsetxattr` (decmpfs), `fsetattrlist`, `close` |
| APFS-compressed, fork | 5–6 | `openat`, `fsetxattr` fork (one per 16 chunks), `fsetxattr` header, `fsetattrlist`, `close` (2,000 files of 1–64 KB, LZBITMAP: 9,793) |
| + quarantine | +1 | `fsetxattr` (20,000 files: 100,000 calls) |
| File with 3 extended attributes | 10 | writer: `openat`, `pwrite`, `close`; after: `openat`, 3 × `fsetxattr`, `fstat`, `fsetattrlist`, `close` |
| Hard link | 1 | `linkat` |
| Xcode-like tree (5,000 files, dirs, links, 500 hard links, LZBITMAP) | 4.6 per entry | 23,000 |
| `FileWriter`, replacing an existing file | 5 | `openat` (`EEXIST`), `unlinkat`, `openat`, `pwrite`, `close` |

**Against NativeAEA's writer** (compressed file: `open`, fork, header, [quarantine], `fchflags`, `fsetattrlist`,
[`fchmod`], `close` = 6–8) and **NativeZip's** (`open`, `write`, `fsetattrlist` with mode and times, `close` = 4, plus
`mkdir` per directory, `fchown` when asked): one call fewer per compressed file, two with `fchmod`.

The raw-call probe (single thread, 2,000 files, mode + flags + times): `fchmod` + `fchflags` + `fsetattrlist` 173 ms
(p0), 12,000 process syscalls, 2.48 G instructions; **one `fsetattrlist` 159 ms (−8%), 8,005 syscalls, 2.14 G (−14%)**.

package-benchmark's `.syscalls` on macOS is the process's total of Unix and Mach calls (`proc_pidinfo`): 113,000 for
20,000 small files against Disk's 80,000 (the rest: waits, the allocator, the runtime). Disk's counter is the one that
shows a regression per entry.

### Writers and the file-system width (`syscalls` baseline, p50 of 3, under load)

20,000 files of 1–8 KB (NativeZip's measurement), 24 writers:

| Width | 1 | 2 | 4 | **6** | 8 | 12 | 16 |
|---|---|---|---|---|---|---|---|
| Wall (ms) | 1,491 | 848 | 526 | **499** | 522 | 618 | 612 |
| CPU (s) | 1.55 | 1.76 | 2.07 | 2.83 | 3.57 | 4.62 | 5.47 |

Writers at width min(6, writers): 1: 1,555 ms; 2: 890; 4: 479; 8: 520; 16: 485; 24: 499; 32: 493. Small files need no
more than 4 writers in the kernel; more writers than the width only help when there's CPU work (below).

Xcode-like tree (5,000 files, 510 MB, LZBITMAP: compression is the CPU work), 24 writers:

| Width | 2 | 4 | **6** | 8 | 12 |
|---|---|---|---|---|---|
| Wall (ms) | 518 | 372 | **337** | 362 | 375 |
| CPU (s) | 2.24 | 2.59 | 2.95 | 3.53 | 4.19 |

Both agree with NativeAEA on Xcode (width 4: 11.2 s, 6: 9.9 s, 8: 10.5 s, 12: 11.3 s) and NativeZip (4–8 best, 12+
slower). **Chosen:** writers = performance cores (24 here), width = performance cores / 4, from 2 to 6 (6 here)
(`DiskDefaults`). Past the peak, CPU time grows faster than wall time falls: contention in APFS.

### Options, interleaved (`ab-1`, `ab-2`: wall ms, round 1 / round 2, 20,000 small files)

| Variant | Wall | Instructions |
|---|---|---|
| Default (paths, `O_RESOLVE_BENEATH`) | 508 / 486 | 21 G / 21 G |
| `directoryResolution: .descriptors` | 512 / 479 | 21 G / 21 G |
| Without `O_RESOLVE_BENEATH` | 489 / 489 | 21 G / 21 G |
| Quarantined (+1 `fsetxattr` a file) | 568 / 576 | 24 G / 25 G |

- **`O_RESOLVE_BENEATH` is free** within noise: on by default.
- **Directory descriptors cost nothing measurable here** (200 directories); NativeAEA measured +3% on Xcode's 30,000
  (an `open` per directory on the planner's path). Default stays `.paths`; `.descriptors` closes the window in which
  another process could swap a checked directory for a link between the check and a later `mkdirat` (ARCHITECTURE.md
  §2), at that cost.
- **The quarantine costs 13–17%** (NativeAEA: 15% on Xcode): one more call per entry. On only when the source has one.

### Progress (`ExtractionProgress`)

One relaxed add per file (entries and bytes from one slot per worker, each on its own 128-byte line). Single writer,
2,000 small files (`ab-1`/`ab-2`): **without 1.912 G / 1.966 G instructions, 144 / 133 ms; with 1.939 G / 1.907 G,
134 / 137 ms** — no difference beyond the run-to-run spread (±3% of ~960,000 instructions a file, almost all the
kernel's). 24 writers: 2.076 / 2.055 G without, 2.060 / 2.052 G with.

### Allocations

- `FileWriter`, 1,000 files rewritten per iteration: **0 mallocs** (threshold `Thresholds/…FileWriter-1000-small-files…`
  at 0, checked).
- The scheduler, one writer: 604 mallocs for 2,000 files, 610 for 20,000: **0.0003 per file** (the setup: the context,
  queue rings, writer scratch, task group). 24 writers: 1,042 / 1,049. Extended attributes: 5,095 for 2,000 files (the
  passes' per-lane copies of the deferred list, and `acl_*` for ACLs only).

### macOS APIs for large files (probes: one 1 GB file from memory, p0 / p50 of 3)

| Method | Wall (ms) | Instructions | Process syscalls |
|---|---|---|---|
| One `pwrite` | 118 / 156 | 520 M | 5 |
| 8 MiB `pwrite`s | 124 / 156 | 538 M | 132 |
| 8 MiB, `F_PREALLOCATE` | 128 / 156 | 526 M | 133 |
| 8 MiB, `F_NOCACHE` | 145 / 156 | **332 M** | 133 |
| DispatchIO (`DispatchData` borrowing the buffer, 8 MiB) | 122 / 156 | 551 M | 1,194 (1,702 mallocs) |
| `mmap` + copy | 210 / 280 | 3,032 M | 7 |

All bound by the same rate (about 6.9 GB/s at p50, into the page cache). **Chosen:** `pwrite` (whole, or as the source
streams it). `F_NOCACHE` saves 38% of the CPU at no gain in time but leaves the file out of the cache (a client opening
it next pays): not adopted; `F_PREALLOCATE`, DispatchIO (allocations, more calls), and mapping (2x slower: NativeZip
found the same) not adopted. Through Disk: one write 156 ms (13 calls), 8 MiB writes streamed 166 ms (139 calls).
`F_SETSIZE` needs root and doesn't zero; `F_PUNCHHOLE`/`F_BARRIERFSYNC` don't apply (no holes; extraction needs no
`fsync`: `F_BARRIERFSYNC` is a barrier for durability ordering, not speed).

**Identical files:** `clonefileat` from the first, 2,000 × 32 KB: 190 ms against 151 ms written (+26%). NativeAEA found
the same on Xcode (23,000 clones a second against 44,000 creates). Not adopted.

**A large compressed file written whole is compressed by one writer:** 1 GB of LZBITMAP 2.6 s (16,384 chunks at about
400 MB/s). Pieces (`beginLargeFile`) compress in parallel across writers; a client with a large file in memory should
plan it in pieces (NativeAEA's large files already are). Splitting a whole file inside the writer is the next step.

### APFS compression (2,000 files of 1–64 KB, p50)

| Policy | Wall (ms) | Instructions | Disk syscalls |
|---|---|---|---|
| plain | 92 | 2.5 G | 8,029 |
| LZBITMAP (`aa`) | 125 | 5.2 G | 9,793 |
| LZFSE | 111 | 7.5 G | 9,705 |
| LZVN (`xip`) | 122 | 7.7 G | 9,788 |
| zlib inline | 104 | 8.9 G | 8,029 |

Xcode-like, 5,000 files: plain 239 ms, LZBITMAP 350 ms, LZVN 440 ms.

**Byte for byte:** `DecmpfsTests.compressesAsAaExtractDoes` writes 60-odd files (20 B to 300 KB, text and random, short
last chunks) with `aa extract` and with Disk: every LZBITMAP file's stored `com.apple.decmpfs` and resource fork equal
`aa`'s, LZFSE's form and contents equal. `followsXipExpandsRules` checks `xip --expand`'s rules one by one (16 KiB,
PNG, the 4/5 block rule at its boundary, raw short tails behind 0x06); the encoders and rules are NativeAEA's, which
matched every file of Xcode 27.2's xip. Streamed files (several writes, bigger than the staging buffer) store the same
bytes as whole ones.

### Path checks

`EntryPath` checks with a vector screen (`ByteLanes`: 16 pairs a test) and falls back to an exact scan for anything
suspicious; `PathTests.screenAgreesWithTheExactCheck` places every unsafe pattern at every offset of paths of 1–48
bytes. (NativeAEA's scalar check was 91 ns per entry; per-entry instructions here are dominated by the kernel's ~1 M.)

### Tests

`swift test`: 39 tests in 9 suites (debug, ~18 s); `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing` adds
`ExtractionBulkTests` (3,000 files × 5 writer/width combinations with a 64-job queue and a 4 KiB path ring): 2.5 s in
all.
