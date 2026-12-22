# NativeCab: results

Microsoft cabinets in Swift: MSZIP, LZX, Quantum, and stored folders, sets of cabinets, and cabinets in Windows programs. How it's
built: `ARCHITECTURE.md`. The codecs' own record: `../BytesCompression/RESULTS.md`, 2026-12-22.

## 2026-12-22: cold cabinets (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (Disk's shared read-ahead, `Disk/RESULTS.md`, same date; "before" had `FolderReader`'s windows of `MADV_WILLNEED`, added the same day, −28% to −36% then):

| Cabinet | Cold | Warm |
|---|---:|---:|
| `lzx.cab` | 143 → 132 (−8%) | 125 → 126 |
| `mszip.cab` | 107 → 98 (−9%) | 95 → 95 |
| `small-10000.cab` | 195–212 → 191–203 (noise) | 186 → 186 |
| `folders.cab` | 15 → 15 | 14 → 14 |

The first form's window ended where the folder's blocks left would at 32 KiB each; blocks stored at 32 KiB and their 8-byte headers
moved that end 8 bytes on with every block, which asked for 8 bytes with each of the last 512 (`gcab -n`, 145.7 MB: 520 `madvise` calls; `F_RDADVISE` now, a few). A reader now asks again only at the end
it last had.

## 2026-12-22: first version (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

**Times here are provisional**: three other streams were building and measuring (load 9–18). Instructions, cycles, mallocs, and system calls
are what this record stands on.

### Against the other tools

Whole programs, `Tools/compare-runs --rounds 3`, minimums; `unwrap` is NativeArchives' release build, which also starts up as `unwrap` does
(63 M instructions, 21–23 M cycles). cabextract 1.12, 7-Zip 26.06, unar 1.10.7, macOS's bsdtar (libarchive 3.7.4). **unwrap, 1** is `--decoders 1 --writers 1
--file-system-width 1 --pass-width 1`; 7-Zip decodes a cabinet on one thread whatever `-mmt` says.

(All but `sample` are the `cabinet-large` test data: `Tools/test-data fetch cabinet-large`.) `lzx`, `mszip`, `quantum`: dickens, mozilla, ooffice, and samba from Silesia (89 MB) in one folder, packed by the tests' encoders to 31–34 MB. `sample`:
DirectX's `Aug2009_d3dcsx_42_x86.cab` (LZX, 3.3 MB to 5.5). `small`: 10,000 files of 1–3 KB, MSZIP. `folders`: eight folders of 4 MB, MSZIP and LZX.

Extraction, wall seconds / G cycles:

| | unwrap | unwrap, 1 | 7zz | 7zz -mmt1 | cabextract | unar | bsdtar |
|---|--:|--:|--:|--:|--:|--:|--:|
| sample | 0.02 / 0.084 | 0.02 / 0.076 | 0.03 / 0.117 | 0.03 / 0.116 | 0.03 / 0.111 | 0.02 / 0.081 | 0.02 / 0.079 |
| lzx | **0.15 / 0.58** | 0.15 / 0.58 | 0.25 / 0.86 | 0.25 / 0.87 | 0.41 / 1.37 | 0.51 / 1.80 | 0.77 / 2.76 |
| mszip | **0.10 / 0.41** | 0.10 / 0.40 | 0.30 / 1.08 | 0.31 / 1.08 | 0.30 / 1.06 | 0.15 / 0.48 | 0.17 / 0.59 |
| small | **0.20** / 3.39 | 0.70 / **2.46** | 0.74 / 2.58 | 0.88 / 2.84 | 0.98 / 3.38 | 0.93 / 3.31 | 0.86 / 3.04 |
| folders | **0.02** / 0.17 | 0.04 / **0.15** | 0.08 / 0.28 | 0.08 / 0.27 | 0.10 / 0.35 | 0.09 / 0.33 | 0.19 / 0.67 |

Verification (`unwrap test`, `7zz t`, `cabextract -t`, `lsar -t`):

| | unwrap | 7zz | cabextract | unar |
|---|--:|--:|--:|--:|
| lzx | **0.15 / 0.54** | 0.20 / 0.72 | 0.42 / 1.55 | 0.47 / 1.70 |
| mszip | **0.10 / 0.36** | 0.27 / 0.98 | 0.37 / 1.34 | 0.12 / 0.43 |
| quantum | **1.04 / 3.88** | 1.22 / 4.45 | 1.70 / 6.21 | 2.04 / 7.51 |
| all 154 of DirectX's cabinets, one command | **0.44 / 1.59** | 0.69 / 2.53 | 1.28 / 4.61 | |

(cabextract's test also computes each file's MD5.) unwrap is first by the clock in every row, on one thread and on all, but `sample`, a tie at the
clock's 10 ms: a small cabinet is mostly start-up, and `unwrap` takes 21 M cycles to start where 7-Zip and Homebrew's bsdtar take 11–15 M. Homebrew's bsdtar
(libarchive 3.8.11) took 0.054–0.062 G cycles for `sample`, fewer than unwrap's 0.065–0.084 in the same minutes; it was behind on the rest (lzx 1.55, mszip
0.50, small 3.21, folders 0.34). Verifying the 87 LZX cabinets one process each, unwrap's start-ups cost it the lead: 3.2 G cycles against 7-Zip's 2.7 G,
of which decoding is 1.2 G.

### Item by item

Every file of DirectX's 154 cabinets (877 files; 87 LZX with 2 MiB windows, 67 MSZIP) has the name, mode, time, size, and SHA-256 cabextract gives it; 7-Zip
extracts the same bytes (`SampleTests`, bulk). The program they come from, read as the cabinet in its resources, gives those 154 cabinets. gcab's cabinets
come out as they went in.

Deliberate differences: 7-Zip's times are an hour off in summer; it and unar ignore the "run" attribute, and unar read-only; bsdtar makes read-only files
executable (0555). Names that are neither marked nor valid UTF-8: `ARCHITECTURE.md`. A set with a missing cabinet: 7-Zip leaves the part it could decode of
a file that goes on in it, this removes the file. Overlapping files: 7-Zip refuses the cabinet. A set whose files were renamed is read only as far as the
cabinets still name each other.

### Counts

| Benchmark (p90) | Mallocs | System calls |
|---|--:|--:|
| `Open-1000`, `Open-10000` | 9, 9 | |
| `Verify-sample`, `-small-1000`, `-small-10000`, `-folders` | 8, 8, 8, 60 | |
| `Extract-small-1000-8P2E`, `-10000-8P2E` | 180, 217 | 4.4, 4.2 a file |
| `Extract-sample-8P2E`, `Extract-folders-8P2E` | 130, 269 | 88, 228 |

Mallocs don't follow the files (37 more for ten times as many). They did, two a file, until `SolidStreamTable.wait`'s lookup became a plain loop: in
unspecialized generic code `first(where:).map` allocated both of its closures.

### Tests

| Suite | What |
|---|---|
| `CabinetTests` | Every method in one cabinet, with few and many writers and buffers; files with gaps, out of order, over one another, and the same twice; names, attributes, dates; reserved areas of 0–200 bytes with each form of checksum; damage to a file, block, folder, or the file's end, and what it leaves; headers cut at every byte and changed at random; ranges; cancellation |
| `SetTests` | A set opened from each member; a block over three cabinets, and split at its first and last bytes; a member missing, another set's, out of place, or damaged in its header or directory; cabinets that disagree; every field of three cabinets changed (bulk: three methods, six changes each); names in another case or leading elsewhere; programs |
| `ReferenceTests` | 7-Zip and cabextract decode what the tests' encoders write (every method and window); gcab's cabinets |
| `SampleTests` (bulk) | Microsoft's cabinets |

Debug: 29 tests in 9 s.

## Not done

- `.msu` and InstallShield's cabinets (`ISc(`, another format of the same name) aren't recognized.
- Compression isn't planned.
- One folder can't be decoded by several cores: every block needs the one before it.
