# NativeZip performance log

Medians (p50) from `swift package --disable-sandbox benchmark`, M3 Ultra (32 cores), macOS 27.2, APFS.
Each step is saved as a named baseline in `.benchmarkBaselines/` and can be re-compared with
`../Tools/bench-table . --metric 'Time \(wall clock\)|Instructions|Malloc' <a> <b>`.
The 2026-11-19 section below compares this machine's numbers with an M1 Max's (baseline `m1max`).

## 2026-12-29: PPMd entries, method 98 (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Read in every way the others are, by BytesCompression's `PPMdZipDecoder` (its speed: `../../BytesCompression/RESULTS.md`). An entry's model takes 1 to 256 MB. One of up to 4 MB stays with its worker's decoder; a larger one takes its size
from a budget before it's decoded and is freed after it: `SystemResources.dictionaryMemory` for a verification, or for an extraction and all of its archives. Tested with eight entries of 256 MB: with 600 MB at most 512 MB were held at once, with
100 MB one at a time. Not measured: what freeing and making large models costs an archive of many entries, or the peak memory of a whole program.

## 2026-12-29: a large entry on several cores (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 13 to 19)

One entry of 212 MB, `unwrap`: DEFLATE `test` 0.230 → 0.110 s, `extract` 0.257 → 0.140 s; bzip2 0.955 → 0.157 and 0.974 → 0.195. Entries are decoded beside each other as before, which costs no extra CPU; one that would leave cores idle when it's begun gets their share (BytesAsync's `DecodingShares`: its part of the bytes that nobody
has decoded, of the machine's cores by their speed; below 2.5 cores one task). Memory from one budget for the archive. The table with memory and the other formats: `../../BytesCompression/RESULTS.md`.

`WinZipAES.verify` derives the one PBKDF2 block that has the two check bytes: one block in place of four for AES-256, 181 K cycles a block. (Not measured after the change.)

**One task's limits and several tasks' are apart** (`MeasuredCores`; `Tools/README.md`, Benchmarks). `Allocations-Extract-one-file` is 69 for one core, where its limit was (69), and 123 for this Mac's ten, however large the entry is: two mallocs for each task's buffer, one for each task, and the engine's. 2,000 files: 98 and
211, and 14 to 17 more for each core beyond (446 was the M3 Ultra's 32). `Allocations-Verify-2000`: 4 and 91 (150 there).

**`Allocations-Extract-sdk-ditto` 14,000 → 311** (188 for one core; its limit was 505, on a Mac whose SDK has no quarantine). `ditto` keeps this Mac's SDK's `com.apple.quarantine` in 6,642 `._` files, and each cost two mallocs: a string of the attribute's name, and an array of its own. Names stay bytes now (Disk's `AppleDouble.read`), and
the attributes of all of them are in one array (`MergedAppleDoubles`). Any ZIP the Finder makes of files with attributes gets that.

## 2026-12-22: Shrink, Reduce, and Implode (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load: counts are the firm numbers)

Methods 1 through 6 are read, by BytesCompression's `PKZIPDecoder` (its `RESULTS.md` has the decoders' numbers and what the formats turned out to be). Here only the
entry's flags go to the mapping now (`DecompressionFormat(zipMethod:uncompressedSize:flags:)`: Implode's window and codes; LZMA's end marker as before), so
extracting, listing, reading, verifying, ZipCrypto, and split archives are the paths every other method takes. `Method.isSupported` asks without a size or flags.

| Row | Instructions | CPU | Time | Mallocs |
|---|---:|---:|---:|---:|
| Extract 21 MB text: Implode (one file, 3 codes) | 230 M | 46 ms | 43 ms | 56 |

The new threshold is `Allocations-Extract-imploded`, 56 mallocs (a deflated file of 32 MB: 69); the other eight are as they were, and pass.

An Implode entry whose window and literal code flags differ may be PKZIP 1.01's or 1.02's, with other lengths. Decoded in one call (unencrypted, up to 1 MiB, in one file), it's there
whole before any of it is handed out, so its CRC-32 is checked first, and if it's wrong, or decoding fails, the other lengths are tried and taken if they give it. That's one more CRC-32 for
such an entry when it's good, and nothing for any other. Otherwise a 1.01 entry fails as damaged, as it does in `unzip`, 7-Zip, and `unar` whatever its size.

**Every stored entry moved the whole decoder**: `contents(of:using:)`, inlined in its caller, copied 7,057 bytes to call `ZipDecoder.checksum`, a method that only read one flag. It cost 1,312
of an entry's 1,796 instructions, and 30 more once the decoder had PKZIP's in it, which is how it was found (by stepping through one entry in both builds). Static now, given the flag.

| 2,000 files of 88 bytes, instructions an entry | Before these methods | With them | Now |
|---|---:|---:|---:|
| Stored | 1,796 | 1,826 | 475 |
| DEFLATE | 3,886 | 3,892 | 3,878 |

DEFLATE's are the mapping's common case, now inlined.

## 2026-12-22: `checkEach`, and names in code page 932 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; baselines `check-each-before` → `check-each-after`)

Verification's loop is BytesAsync's `checkEach`, shared with LHA, StuffIt, and XAR. Interleaved, three rounds each:

| Verify 2,000 small files (parallel) | Before | After |
|---|--:|--:|
| Mallocs | 150 | 150 |
| Instructions | 162.0 M | 161.0 M |
| CPU | 18.0 ms | 17.9 ms |
| Wall | 1.20 ms | 1.13 ms |

("Before" was built with BytesCompression from earlier the same day, without its gzip padding, RAR, LZX and Brotli changes;
everything else was the same. The mallocs, and the opening rows, don't depend on it.)

Names that are neither UTF-8 nor given in Unicode are read in code page 932 when together they look Japanese
(`CodePage932.Evidence`), by a second walk over the directory that only an archive with such a name takes. Opening others costs
what it did or less (what an entry's header says of its origin is worked out in one place now):

| | Before | After |
|---|--:|--:|
| Parse central directory (2,000 entries), instructions | 1.859 M | 1.829 M |
| The same, DOS times only | 1.601 M | 1.556 M |
| `Allocations-Open-2000`, `-Open-split-2000` | 3, 3 | 3, 3 |

With unar 1.10.7 on made archives, whole and as `.zip.001`, …: the same Japanese names (`NameTests.unarAgrees`). Names in
code page 437 stay right, where unar reads them as Windows-1252; that code page's stay wrong here and right there.

## 2026-12-22: split archives (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load: counts are the firm numbers)

`NAME.z01`, …, `NAME.zip` (`zip -s`, WinZip's naming) and `NAME.zip.001`, … (`7zz -v`) open from any of their files, through
Disk's `MappedParts`. The records of the first kind name a disk and an offset on it: the end record's and ZIP64's, the
locator's, and each entry's (its ZIP64 field too, after the sizes and offset that are there). An entry in one part is read as
in one file; one that goes on into the next has its compressed bytes staged, as an encrypted entry's are, or, stored, is
given a part at a time. Before today a spanned ZIP64 archive wasn't refused but misread (the check came after ZIP64's
return).

100 MB in nine parts of no page's size, one worker (`extract`):

| | Whole: instructions, cycles | Nine parts | `7zz` 26.06 `-mmt=1` on the parts | `unar` 1.10.7 |
|---|--:|--:|--:|--:|
| One deflated entry, cut eight times | 839 M, 439 M | 845 M, 442 M | 3,297 M, 1,377 M | 1,640 M, 668 M |
| One stored entry | 82.9 M, 43.6 M | 84.4 M, 41.5 M | 197 M, 121 M | 512 M, 164 M |

Staging the whole of a cut entry, not only around its cuts, costs that 0.7%: borrowing each part's run isn't worth another
kind of input.

One file, before and after (instructions): opening the SDK's 6,649 entries −0.2% to +0.1%, reading them +0.05%,
AES and ZipCrypto entries 0.0%. Entries' disks are placed by a second pass over the directory, for sets only: as a parameter
of the parser they cost every entry of every archive 19 instructions (2%).

Mallocs: every threshold as it was; `Allocations-Open-split-2000` 3 (as one file), `Extract-split-2000-files` 500 (500),
`Extract-split-one-file` 70 (69).

## 2026-12-22: one closure for every worker (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

Limits lowered to what the shared worker closure leaves (`Disk/RESULTS.md`, same date).

Allocations-Extract-sdk-ditto 873 → 778, -Extract-2000-files 533 → 500, -Verify-2000 169 → 150.

## 2026-12-21: tasks sized by the work (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; p90 mallocs)

Disk's changes of the same date (`../../Disk/RESULTS.md`): `Allocations-Extract-2000-files` 556 → **533**,
`Allocations-Extract-sdk-ditto` 954 → **873**, thresholds with them.

## 2026-12-11 malloc round total (`sweep-after` → `round-after`, quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Both ZIP batches below plus Disk's allocation-free lane jobs and writer clamp, Bytes' `RawStorage` and waiter queues.

| Row | sweep-after mallocs | round-after mallocs |
|---|---:|---:|
| Parse central directory (2,000 entries) | 2,290 | 3 |
| Inflate/Zstd/Stored + CRC rows (all) | 1–4 | 0 |
| Verify 2,000 small files (parallel): Bytes | 341 | 169 |
| Extract 2,000 small files (1 worker) | 760 | 122 |
| Extract 2,000 small files: Bytes | 1,312 | 724 |
| Extract 20,000 small files | 4,583 | 705 |
| Extract 32 MB text: Bytes | 280 | 77 |
| Extract 8 archives of 64 MB text (one pool) | 2,981 | 427 |
| Extract SDK-shaped: ditto | 4,511 | 1,447 |
| Extract SDK-shaped: zip -ry | 2,821 | 1,141 |
| Extract coverage tree: ditto AppleDouble | 1,830 | 1,040 |

Syscalls −6.5% on the 2,000-file rows, −1% at 20,000. "Floor: create + write 2,000 files (no decoding)" rose 6,000 →
8,000 because it read the now-computed `ZipEntry.path` inside the measured loop; its paths are now made before
measuring (0 mallocs: the row is the kernel's cost alone). No thresholds in this package. Times: two quiet reruns of
the 8-archive row read 66/71 ms against 71 (`round-after`'s 91 was an outlier).

## 2026-12-11 malloc round: names as bytes (baselines `b-before` → `b-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

`ZipEntry`'s name is no longer a stored `String`: an internal `ZipEntry.Name` is a byte range in the mapped central
directory (the entry holds the `MappedFile`), or an owned `String` only where the name was converted (code page 437,
the Unicode path extra field, MS-DOS backslashes). `path` is computed; the decoder carries the `Name` for its errors;
planning sanitizes from the bytes; AppleDouble merging finds targets with Disk's `AppleDouble.target(ofBytes:)` in a
byte-keyed `NameTable` (one `[Int32]`, FNV-1a), counts candidates before collecting them (none: nothing allocated),
reuses one buffer, and reserves its set and dictionary. `ExtractionSettings.expectedWork` is set from the entries by
both `extract` entry points. Benchmarks: the parse rows build their path outside the loop and use `init(path:)`;
the decoding rows (one iteration a sample) decode once before measuring; the SDK-shaped and 20,000-file configs are
capped at 5 s. `b-before` is the same tree with names forced back to owned `String`s and the old String-keyed merging
(the code before this change, by its allocations).

| Row | Mallocs before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| Parse central directory (2,000 entries) | 2,290 | 3 | 5.78 M | 1.77 M |
| Parse (2,000 entries, DOS times only) | 2,294 | 5 | 5.73 M | 1.72 M |
| Extract SDK-shaped: ditto | 3,203 | 1,912 | 7.68 G | 7.44 G |
| Extract SDK-shaped: zip -ry | 1,302 | 1,301 | 7.46 G | 7.46 G |
| Extract coverage tree: ditto AppleDouble | 1,155 | 1,069 | 2.15 G | 2.17 G |
| Extract 2,000 small files (1 worker) | 132 | 132 | 2.73 G | 2.80 G |
| Extract 2,000 small files: Bytes | 735 | 735 | | |
| Extract 32 MB text: Bytes | 78 | 77 | 169 M | 169 M |
| Verify 2,000 small files (parallel) | 189 | 193 | 162 M | 161 M |

Syscalls unchanged (±0.4%). Extract and Verify don't rise: Verify's ±4 is which of its 32 workers claim work; the
2,000-file rows' instructions are file system work (±9% between runs, comment in the benchmarks). Matching is by bytes
now, not String's canonical equivalence: an AppleDouble `._café` in NFD no longer attaches to a `café` in NFC (ditto
writes both from one name; Disk folds the forms on the volume anyway). Not timed: the shared `MappedFile`'s retains on
every entry copy (one refcount for all writers) want a quiet-machine timing of the extraction rows.

## 2026-12-11 malloc round, batch 2: verify by the work, link scratch, tags (baselines `b2-before` → `b2-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

`verify` sizes its workers as Disk sizes writers: `min(maxConcurrency, entries with data, 1 + MiB decoded)` (sum
saturated), with no clamp of its own beyond that (`forEachClaimed` starts no worker past the items and makes state at
the first claim). Its selection is one reserved `[Int]` of indices into the entries, sorted in place for largest-first,
instead of a `filter`ed `[ZipEntry]` plus a `sorted` index array. Planning decodes symbolic links' destinations into one
scratch buffer kept by the extractor (was a new `[UInt8]` per link), and reserves the plan tags once per archive.

| Row | Mallocs before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| Verify 2,000 small files (parallel) | 265 | 169 | 162 M | 161 M |
| Extract SDK-shaped: ditto | 1,908 | 1,748 | 7.94 G | 7.80 G |
| Extract SDK-shaped: zip -ry | 1,296 | 1,136 | 7.84 G | 7.55 G |
| Extract coverage tree: ditto AppleDouble | 1,071 | 1,055 | 2.20 G | 2.19 G |
| Extract 2,000 small files (1 worker) | 132 | 122 | 3.00 G | 2.64 G |
| Extract 2,000 small files (8 workers) | 348 | 337 | 2.96 G | 2.83 G |
| Extract 2,000 small files: Bytes | 735 | 724 | 2.91 G | 2.88 G |
| Extract 32 MB text: Bytes | 77 | 77 | 169 M | 169 M |

Syscalls unchanged (±0.7%). The SDK-shaped rows' −160 are the per-link buffers; the 2,000-file rows' −10/−11 are
`record.tags` growth; their instruction changes are file system noise (±9%). Verify's −96: fewer workers (tasks,
slabs, decoders) and no growth in the selection. Not timed: Verify on fewer workers wants a quiet-machine timing
against the old 32.

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (the 2026-12-10 section's change, with Bytes', Disk's, and
BytesCompression's): the full suite in a worktree at 26c0059 and in a frozen copy of the working tree, one after the
other. Judged by instructions and mallocs only (Spotlight and another agent's tests were running). The rows below moved
more than 1% at the p50 or more than 2 mallocs; the other 38 didn't (`Tools/bench-table . sweep-before sweep-after`).

| Row (p50s) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| Extract 2,000 small files (1 worker) | 3.456 G | 2.682 G | -22.4% | 761 | 760 |
| Extract 2,000 small files (1 worker), progress | 2.959 G | 3.681 G | +24.4% | 761 | 760 |
| Extract 2,000 small files (2 workers) | 3.41 G | 3.049 G | -10.6% | 801 | 802 |
| Extract 2,000 small files (4 workers) | 3.32 G | 3.301 G | -0.6% | 887 | 890 |
| Extract 2,000 small files (8 workers) | 3.582 G | 3.787 G | +5.7% | 787 | 795 |
| Extract 2,000 small files: Bytes | 3.815 G | 3.695 G | -3.1% | 1,281 | 1,312 |
| Extract 2,000 small files: Bytes, progress | 3.569 G | 2.982 G | -16.4% | 1,292 | 1,310 |
| Extract 20,000 small files | 22 G | 22 G | 0% | 4,547 | 4,583 |
| Extract 20,000 small files, progress | 22 G | 23 G | +4.5% | 4,559 | 4,579 |
| Extract 20,000 small files, quarantined | 27 G | 27 G | 0% | 4,555 | 4,571 |
| Extract 8 archives of 64 MB text (one pool) | 2.68 G | 2.68 G | 0% | 3,083 | 2,981 |
| Extract SDK-shaped: ditto | 8.011 G | 8.007 G | 0% | 4,507 | 4,511 |
| Extract SDK-shaped: zip -ry | 7.579 G | 7.999 G | +5.5% | 2,803 | 2,821 |
| Extract coverage tree: ditto AppleDouble | 2.173 G | 2.173 G | 0% | 1,808 | 1,830 |
| Floor: create + write 2,000 files (no decoding) | 2.754 G | 2.615 G | -5.0% | 6,000 | 6,000 |
| Floor: create + write 2,000 files via openat | 2 G | 2.51 G | +25.5% | 2,000 | 2,000 |
| Parse central directory (2,000 entries) | 4.379 M | 4.28 M | -2.3% | 2,290 | 2,290 |
| Verify 2,000 small files (parallel): Bytes | 197 M | 171 M | -13.2% | 350 | 341 |

The extraction rows' instructions are the kernel's spread, not the change's: the `Floor` rows (no NativeZip code)
moved −5% and +25%, and two more rounds of the suspect rows, before and after alternated, overlap (minimums: `Extract
SDK-shaped: zip -ry` 7.70–7.81 G before, 7.58–7.94 G after; `1 worker, progress` 2.59–2.87 G and 2.64–2.76 G). The
decoding rows (`Inflate`, `Extract 32 MB`, CRC) are within 0.5%. Mallocs: the extraction rows gained about one per
writer (`WriterLocal`'s slot; +18 to +31 with Disk's 24 writers by default, −1 to +8 with 1–8 workers), as expected;
verification lost 17 at the minimum (346 → 329). No `Thresholds/` here.

## 2026-12-10: shared worker loop, writer-local decoders, record loops, Disk's settings (baselines `phasec3-before` → `phasec3-after`, M3 Ultra, under load)

`NativeArchives/ARCHITECTURE.md`'s shared shape, phase C3. Verification claims entries through BytesAsync's
`forEachClaimed` (NativeZip's own `Concurrency.swift` is gone; one worker keeps archive order) and returns
`[ZipExtractionFailure]`, throwing `.cancelled` only when entries went unchecked; the writers' decoders are Disk's
`WriterLocal` slots instead of raw pointers; the extra-field loops are Bytes' `forEachRecord(…stoppingAtIncompleteRecord:
true)`; NTFS times go through Disk's `Timestamp(windowsFileTime:)` (exact; the old `Double` route was up to 0.8 µs off);
options carry `disk: ExtractionSettings`. M3 Ultra (24P+8E), macOS 27.2.1, Swift 6.4.4; load average 18–37 (other
agents building): instructions and mallocs only.

| Row | Instructions before | after | Mallocs before | after |
|---|---:|---:|---:|---:|
| Parse central directory (2,000 entries) | 4.391 M | 4.293 M (−2.2%) | 2,290 | 2,290 |
| Verify 2,000 small files (parallel): Bytes | 198 M | 170 M (−14%) | 342 | 309 |
| Extract 2,000 small files (1 worker) | 3,009 M | 3,171 M | 759 | 760 |
| Extract 2,000 small files (1 worker), progress | 2,886 M | 2,693 M | 759 | 760 |
| Extract 2,000 small files (2 workers) | 3,146 M | 3,121 M | 801 | 804 |
| Extract 2,000 small files (4 workers) | 3,236 M | 3,307 M | 885 | 889 |
| Extract 2,000 small files (8 workers) | 3,230 M | 3,251 M | 788 | 798 |
| Extract 2,000 small files: Bytes | 3,100 M | 3,546 M | 1,290 | 1,294 |
| Extract 2,000 small files: Bytes, progress | 3,137 M | 3,456 M | 1,283 | 1,303 |

The extraction rows' instructions are the load's, not the change's: the two 1-worker rows do the same work and moved
+5.4% and −6.7%; their syscalls (9,831 → 9,855) and mallocs (+1 to +20) barely moved. Verification runs a worker per core (32 here,
10 on the M1 Max that measured 137), which most likely explains the two machines' malloc counts; not measured by
worker count.

## 2026-11-28 (step 8): records inlined for certain, signatures as `@Magic` (baselines `macro-before` → `macro-p1` → `macro-p1b` → `macro-p3`, M1 Max)

| Row | `macro-before` | `@inline(always)` generated | + Bytes' wrappers | + `@Magic`, new records |
|---|---:|---:|---:|---:|
| Parse central directory (2,000 entries) | 4.321 M | 4.334 M | 4.301 M | 4.301 M |
| Locate 2,000 payloads | 3.297 M | 3.297 M | 3.297 M | 3.297 M |
| Parse central directory: original ByteReader (control) | 5.870 M | 5.853 M | 5.870 M | 5.870 M |

With only the generated members forced inline, `reader.read(CentralDirectoryHeader.self)` stayed a call (Bytes' generic
wrapper outgrew its `@inline(__always)`); forcing the wrappers too removed it (−0.5%). The control row's ±0.3% is the
noise. `LocalFileHeader`, `EndOfCentralDirectory`, `Zip64Locator`, and `Zip64EndOfCentralDirectory` replaced hand
reads at the same instruction counts. A trailing-span probe (name, extra field, and comment in one `~Escapable` view
with one bounds check) measured 4.289 M (−0.3%, the control row's noise) and was reverted (`macro-p4-probe`).

## 2026-11-28 (step 7): an archive's own duplicates through Disk (baselines `step7-before` → `step7-after`, M1 Max, under load)

Other agents were building throughout: instructions and mallocs only.

**What changed.** NativeZip's own ordering is gone: `ClaimKey` (whose `==` compared non-ASCII names by canonical
equivalence while its hash took their bytes, so an NFC/NFD pair trapped a dictionary: "Duplicate keys of type
'ClaimKey'", 9 runs in 60 in the measurement, 5 in 10 here on a zip of 200 such pairs with the old `nunzip`),
`Contents.replaces`, and `SourceState.waitUntilWritten`. Disk orders replacements and decides what's one item (folded,
confirmed by the volume). New: `ZipExtractionOptions.duplicates` (`DuplicatePolicy`, default `.keepLast`) for
`ZipArchive.extract`, and `ZipExtractor.extract(…, duplicates:)` for several archives (one policy per extraction, as
Disk's). Symbolic links are planned in archive order (they were planned after every archive), so a later file replaces,
or loses to, an earlier link as any entry does. `-n`, the prompt, `-f`, and `-u` decide an earlier entry's item from the
plan (`Planner.claim(at:)`: its kind and time) before looking at the disk, so they no longer depend on which writer got
there first; they do so under `.keepLast` (the only policy where planning such an entry means replacing), and under
`.keepFirst` and `.fail` the entry goes to Disk to be dropped or failed. The default path (`.always`, every entry)
looks nothing up. A package-level `beforeWrite` hook on the options lets tests hold back one entry's writer.

**unzip, probed** (`~/Scratch/step7-zip7z.noindex/probe/run-probes.sh`, the measurement's `a`–`e` archives; case-
insensitive APFS):

| | one name twice, case pair, NFC/NFD pair | a file, then `DATA/x.txt` |
|---|---|---|
| `unzip` (asks) | answered `y`: the later; `n`: the first; EOF: "None", the first, **exit 1** | `checkdir error`, exit 2 |
| `unzip -o` | the later (its spelling) | the same |
| `unzip -n` | the first, nothing printed for the later | the same |
| `unzip -u` | the first (the later isn't newer: same time) | the same |
| `unzip -f` | nothing (neither is on disk) | nothing |

So: the default stays `.keepLast` with `overwrite` `.always` (`-o`); `-n` is `.keepFirst` (or `.never` under
`.keepLast`, which skips with an event); unzip's default is the prompt under `.keepLast` (yes replaces, no keeps the
first). `.fail` is unzip's EOF answer without the prompt: the first stays, the rest is extracted, the extraction fails at
the end.

**Tests** (`DuplicateTests`, fast; three forced orders: the earlier file's writer held back 60 ms, the later's, or both
queued behind a held file with one writer): one name twice, a case pair, an NFC/NFD pair, a pair in a subdirectory,
under each policy; directories twice (merged), a file then `DATA/x.txt`, the directory first; a link then a file, a file
then a link, a link with a file beneath (nothing written through it); 200 NFC/NFD pairs under every policy and every
overwrite policy (no trap); `-n`, the prompt both ways, `-u` both ways, and `-f` on an archive's own duplicates; progress
reaching its totals; `.fail` thrown after everything else; top-level names decomposed (`decomposesNames`: one name for an
NFC/NFD pair; as stored, two). Bulk (`SDKShapedBulkTests`): both SDK-shaped zips against `ditto -x -k`'s manifests,
6,649 items each; the deliberate differences, listed in the test: directories' archived times (ditto's read now: 456 in
`sdk-ditto.zip`, 77 in `sdk-zip-ry.zip`), and in Info-ZIP's archive odd seconds from the extended timestamp, where
ditto reads the MS-DOS time and rounds them up (1,519). Their top-level names: one, `MacOSX.sdk`.

Each fix broken once, its test seen failing: the policy not passed to Disk (`collidingFiles`, `linksTakeTheirPlaceInOrder`,
`normalizationPairsDontTrap`, `failingDuplicatesThrowAfterEverythingElse`: 102 issues); `claim(at:)` skipped (the disk
alone: `overwriteAndUpdateDecideFromThePlan` fails with the earlier writer held back and with both queued, as it
should; with the later held back the earlier is on disk in time); links planned after the files
(`linksTakeTheirPlaceInOrder`, every policy and order). The trap: the old `nunzip` (14:02 build) on
`~/Scratch/step7-zip7z.noindex/probe/nfc-nfd.zip` trapped in 5 of 10 runs; the new code extracts the same 200 pairs nine
ways in the test.

**Numbers** (`Tools/bench-table . step7-before step7-after`; times not compared):

| Row | Instructions | Mallocs |
|---|---|---|
| Extract 2,000 small files: Bytes | 2,691 M → 2,657 M (−1.3%) | 3,075 → 3,059 |
| Extract 2,000 small files (1 worker) | 2,657 M → 2,636 M (−0.8%) | 2,955 → 2,939 |
| Extract 2,000 small files (8 workers) | 2,722 M → 2,632 M (−3.3%) | 3,075 → 3,059 |
| Extract 20,000 small files | 23.0 G → 22.0 G (−4.3%) | 1,207 → 1,189 |
| Extract 32 MB text: Bytes | 169 M → 169 M | 118 → 114 |
| Extract 8 archives of 64 MB text (one pool) | 2,680 M → 2,674 M | 269 → 263 |
| Extract coverage tree: ditto AppleDouble | 2,420 M → 2,378 M (−1.7%) | 7,995 → 7,203 (`ClaimKey`'s strings for non-ASCII names) |
| Extract SDK-shaped: ditto (new) | 11.0 G | 84 K (AppleDouble merging: about 12 an item, as the coverage row) |
| Extract SDK-shaped: zip -ry (new) | 7.85 G | 10 K |

The other rows: the 2,000-file ones (2 and 4 workers, progress) −0.5% to −4.2% instructions, the 32 MB ones (every
method) within ±0.6%; mallocs −4 to −18 everywhere, flat in the entry count. No thresholds in this package.

## 2026-11-25: replacements wait on the standard library's `Continuation` (open item 6; no benchmark change)

A replacement (an archive path planned again) waited for the earlier job on a `CheckedContinuation` in an array of
tuples; it's now a `WaiterQueue` of noncopyable waiters and `wait(in:_:)`, and `written(_:)` takes every waiter for the
tag with `removeAll(where:)` (no allocation when none waits, the usual case). New test: `replacesEachPathTwiceInOrder`
(16 paths, three copies each; a lost wake-up hangs it, checked by breaking the wake). No row measures replacements; the
path is rare (`waitUntilWritten` returns at once unless a writer holds the earlier copy).

## 2026-11-24, latest: the archive-coverage set, its tests, and a row (M1 Max, under load)

Tests and benchmarks now run on generated sets only; the Xcode archives in `~/Scratch` are for opt-in timing and
NativeAEA's conformance check (AGENTS.md). The new set, `archive-coverage` (`Tools/test-data fetch archive-coverage`,
generator `Disk/Fixtures/archive-coverage`, about 100 MB, 20 s), is one deterministic tree (fixed seeds and times; two
runs give the same manifests item for item) with what an extraction meets: 2,000 small files in 40 directories, large
text, random and zero files, 24 levels, 255-byte ASCII and UTF-8 names and an 800-byte path, NFC and NFD names, emoji,
relative, absolute, dangling, directory, chained, and parent symbolic links, hard links across directories, extended
attributes (empty to 200 KB, Finder info, resource forks, on a directory and on a link), ACLs, read-only, private,
setuid, setgid, and sticky modes, `UF_HIDDEN` and `UF_NODUMP`, and APFS-compressed files of each codec; plus a tree of
names that collide only by case, made on a case-sensitive disk image. NativeZip's archives of it: `ditto -c -k
--sequesterRsrc --keepParent` (`tree-ditto.zip`) and `zip -r -y` (`tree-zip-y.zip`), with the manifests of what
`ditto -x -k` made of each at generation time (DiskTestSupport's `TreeManifest`: type, mode, flags, time, size, SHA-256,
link target, attributes by size and SHA-256, ACL text, hard-link groups; paths compared by their bytes).

**What NativeZip does differently from `ditto -x -k`** (each in the tests' tables, which must stay exact):

- `ditto` sets a directory's time before writing the files in it, so only directories holding nothing but directories
  keep their archived time (Archive Utility's order, AGENTS.md 2026-11-21); NativeZip sets every directory's.
- `ditto -x -k` drops the AppleDouble entry `ditto -c` writes for a symbolic link's attributes; NativeZip sets them
  on the link.
- For paths too long for a `._` name beside them, `ditto` leaves empty directories under `__MACOSX`; NativeZip makes
  none.
- `ditto -x -k` reads Info-ZIP's times an hour late (the archived local time with today's daylight-saving offset; the
  tree's times are in September, the set was made in November), so zip-y.json's times depend on where and when it was
  made: the test computes those differences from source.json. NativeZip reads the extended-timestamp field's UTC time.
- Everything else matches: contents, names byte for byte (NFD and NFC as archived; `decomposesNames` off), modes
  (special bits dropped by both by default), ACLs and resource forks from AppleDouble, flags (both drop `UF_HIDDEN`,
  `UF_NODUMP`, and `UF_COMPRESSED`: ZIP has no field for them), hard links as copies.
- Case collisions (`collisions-ditto.zip`, `collisions-zip-y.zip`): `ditto -x -k` reports them and carries on (exit 1)
  with a mixed tree; NativeZip replaces files (its default) and stops with `Already exists: collisions/Name` at a file
  where a directory is.

Tests: `ZipCoverageTests.extractsDittosArchiveAsDittoDoes` (fast, 1.7 s in debug), `ZipCoverageBulkTests` (Info-ZIP's
archive, one writer, the collisions).

**Row** `Extract coverage tree: ditto AppleDouble` (taken while NativeAEA's conformance check extracted Xcode, so times
are under load; 8 samples), beside `Extract 2,000 small files: Bytes` from the same run:

| Row | Instructions | Mallocs | Syscalls | Wall p50 |
|---|---|---|---|---|
| Extract 2,000 small files: Bytes | 2,825 M | 2,409 | 11 K | 192 ms |
| Extract coverage tree: ditto AppleDouble (2,170 items, 2,066 of them files; 4,436 ZIP entries) | 3,215 M | 23 K | 18 K | 204 ms |

The coverage tree's mallocs are ten times the plain tree's for about as many items: nearly every item has an
AppleDouble entry (the generator's session put `com.apple.provenance` on everything), and merging them costs about 9
allocations an item. Not chased here; `Tools/allocations --history` would attribute them.

## 2026-11-24, later (fix plan D4): LZMA's output limit in the decoder (baselines `fix-E1-before` → `fix-E1-after`)

`Writeups/BytesCompression-Review-2026-11-23.md` §3.8. An LZMA entry whose stream ends with its marker
(general-purpose flag bit 1) gave the decoder no size, only a window hint, so `ZipDecoder` counted the output itself
(`outputLimit`, `produced`) and threw `sizeMismatch` after the chunk that ran past the entry's size: up to 1 MiB of
output past it, and in the whole-buffer path (small unencrypted entries) the decoder decoded on to the buffer's end
and failed as `.decoding(.mismatch)`. Now `DecompressionFormat.zipLZMA` gives the size as `.lzma(maximumSize:)`, which
BytesCompression's decoders enforce exactly, both streaming (`LZMADecoder`) and whole (`LZMA2Decoder`): the symbol
that would write the first byte past it throws `BytesError.limitExceeded`, nothing past it is written. `ZipDecoder`
keeps only the size, to report that as before: `sizeMismatch(entry, expected: size, actual: size + 1)` (the decoder
stops at the first byte past; `ZipError`'s doc says so). Its own counting is gone.

- Tests: `LZMADecoderTests.endMarkerStreamPastItsSizeStopsThere` (three vectors at their size less one, half, and 1:
  whole path) and `StagedInputTests.endMarkerLZMAPastItsSizeStopsThere` (a ZipCrypto entry, so streamed from staged
  input). With the decoder's maximum ignored, both fail (12 issues): the whole path's error was `.decoding(.mismatch)`,
  and the streamed one the per-chunk size check's `sizeMismatch`, after the chunk past the size.
- Instructions: every row equal (`Inflate + CRC … LZMA`, `xz`, and the other methods: 0.0 to ±0.1%; the benchmark
  archives' LZMA entries have no end marker, and the per-chunk counting cost nothing measurable either).

## 2026-11-24 (fix plan, phase A): contents checked per chunk, staged input's end

The fixes for `Writeups/BytesCompression-Review-2026-11-23.md` (reproducers in
`~/Scratch/compression-review-2026-11-23/`).

**Contents stop at the recorded size (A1, review §1.2).** Both `contents(of:…)` forms (the decoder's own loop for
`ZipError` bodies, and `readContents` for bodies with their own errors) checked an entry's size only after its last
chunk, so a streamed entry was handed to the body whatever it decoded to: a 1 MB entry declaring 2 MiB (zeros) streamed
a gigabyte through `nunzip -p`, and `contents(of:) -> Data` appended all of it. Now each chunk is checked before the
body sees it (`sizeMismatch` at the first past the size; `nunzip -p` writes about 1.1 MB). A stored entry is refused
before the body when its stored (compressed) size isn't its recorded size: nothing ties the two together, so a stored
entry claiming a gigabyte compressed and 10 bytes uncompressed was handed over whole. Extraction already checked per
chunk (`ZipContentSource`). Tests `HostileSizeTests.contentsStopAtTheRecordedSize` (with the check disabled, the body
saw 8 MiB) and `storedEntryLargerThanItsSizeIsRefused`.

**An encrypted entry's frames (A2, review §1.1).** `ZipDecoder` stages decrypted input for `ChunkedDecompressor`; a
ZipCrypto zstd entry of two frames whose first ended exactly where the first 256 KB fill did was refused ("Size
mismatch … expected 263132 bytes, got 262132"): the frame's end was taken for the entry's. `ChunkedDecompressor` now
treats such an end as final only once the input has ended (BytesCompression/RESULTS.md, 2026-11-24); `refillInput`
ends the staged input when the ciphertext is used up, and no longer throws itself when there's none. Test
`StagedInputTests.twoFramesWithTheFirstEndingAtAFill` (first frame `stagingCapacity` − 1, exactly, + 1 bytes;
encrypted in the test with ZipCrypto); `zz-boundary.zip` now tests OK. NativeZip's 63 tests pass.

## 2026-11-23 (stage 3): sizes bounded where the directory is parsed; LZMA's reset by groups (baselines `stage3-before` → `stage3-after`, M1 Max)

**The trap.** A ZIP64 extra field gives 64-bit sizes and offsets, and the parser took them as given. An archive of `x`
and `._x` whose `._x` claimed 2^63 bytes ended the extraction with SIGTRAP before anything was written: `expected.bytes +=
Int(clamping: entry.uncompressedSize)` clamped to `Int.max`, and the next file's addition overflowed. Two more sites waited
behind it: an offset near 2^64 plus an archive's leading bytes (`localHeaderOffset + leading`, UInt64, a trap while parsing
an archive with data before it), and the AppleDouble merge's `reserveCapacity(Int(entry.uncompressedSize))` (up to 64 MB
reserved on a claim; the 64 MB guard before it kept `Int(_:)` from trapping).

**The fix, at the source.** `readCentralDirectoryEntry` refuses any compressed size, uncompressed size, or local header
offset of 2^62 or more after ZIP64 resolution (`ZipArchive.maximumSize`; NativeAEA's root header's bound), as
`ZipError.invalidRecord(.invalidValue, "central directory entry N")`; the ZIP64 end record's entry count, directory size, and
offset get the same bound. Below 2^62 every value converts to `Int`, and an offset plus the leading bytes, or a size plus a
position, can't overflow. Totals over many entries still can (four entries of 2^62 − 1), so `ZipExtractor.add` sums the
expected and unplanned bytes with saturation, and Disk's `ExtractionProgress.addExpected` saturates too (two archives each
saturated at `Int.max` trapped there). The AppleDouble merge reserves at most 64 KiB and grows as it reads.

Tests (`HostileSizeTests`, archives built in the test, nothing checked in), each failing before the fix (two by trapping:
signal 5) and passing after:

| Test | Before | After |
|---|---|---|
| `sizePastIntMaxIsRefused`: the reproducer, `._x` at 2^63 | parsed (extraction then trapped) | refused at parse |
| `fieldsAreBoundedAtTwoToThe62` (each of the three ZIP64 fields): 2^62 refused, 2^62 − 1 accepted and read as given | 2^62 accepted | as stated |
| `offsetWithLeadingDataIsRefused`: offset 2^64 − 1 after 16 leading bytes | trap (UInt64 overflow) in `ZipArchive(url:)` | refused |
| `largestAcceptedSizesExtractWithoutOverflow`: four entries of 2^62 − 1, a real one, a false 64 MB `._small`, added twice to one extractor with progress | trap summing | 10 size mismatches, the real files written, `expectedBytes == Int.max` |

Cost: "Parse central directory (2,000 entries)" 4,309 → 4,325 K instructions (+0.4%, the three compares per entry); the
rest of the parsing and locating rows within ±0.3%.

**The input-conversion sweep, NativeZip.** Every conversion and checked addition of a directory value was read: the
`UInt64(UInt16/UInt32)` widenings of the fixed header; `Int(header.nameLength)` and the other 16-bit lengths; `UInt32(UInt16)`
IDs; `readSizedID`'s `value <= UInt32.max` before `UInt32(_:)`; `ZipContentSource`'s `Int(exactly:)` of the size;
`ZipDecoder`'s `Int(exactly:)` before the formats; `contents(of:)`'s `Data(capacity: min(size, 1 << 30))`; the extraction's
`Int(clamping:)` sizes (now each below 2^62, summed with saturation); `Int32(index)` for entry and tag numbers (an archive
would need 2^31 entries, a central directory of at least 98 GB: not reachable); the benchmark-only `ByteReader` parser's
`Int(clamping:)`. Reachable: the three sites above, all fixed.

**LZMA's reset** (BytesCompression's change: `LZMAWorkspace` reset a 16-byte group per store) on new rows, `small.zip`'s
2,000 files (4–16 KB) each as its own LZMA or xz entry (`Fixtures.prepareSmallMethod`, one `xz -6` run, the archive written
by the fixture):

| Row (instructions) | before | after |
|---|---:|---:|
| Inflate + CRC 2,000 small files: LZMA | 1,423 M | 1,366 M (−4.0%) |
| Inflate + CRC 2,000 small files: xz | 1,427 M | 1,370 M (−4.0%) |
| Inflate + CRC 32 MB text: LZMA / xz; Extract 32 MB text: LZMA / xz | 1,412 / 1,427 / 1,444 / 1,459 M | equal (≤ +0.1%) |
| Every other decode row; mallocs on every row | | equal |

(28 K instructions per entry, the reset's count. "Extract 2,000 small files: Bytes" read −7.8%: kernel work, which moves
±5–10% between runs, as before.)

## 2026-11-23 (later): the decoding pump moved to BytesCompression (baselines `unify-before` → `unify-after`, M1 Max)

`ZipDecoder`'s buffers, its three modes (whole, history, stream), and its stepping are BytesCompression's
`ChunkedDecompressor` now; the method `switch` and the LZMA header are `DecompressionFormat(zipMethod:uncompressedSize:)`,
`LZMAProperties(zipHeader:)`, and `.zipLZMA(_:uncompressedSize:hasEndMarker:)`. What's ZIP's stayed here: decryption
(into the pump's staged input, which returns `.needsInput` mid-chunk and resumes it), the LZMA end-marker limit, CRC-32,
and `ZipError`. Every decoding row is equal (Inflate + CRC: text 147 M, bzip2 1,534 M, LZMA 1,412 M, xz 1,427 M,
ZipCrypto 241 M, AES-256 181 M), but 2,000 small files 162 → 161 M and the stored ZipCrypto row 493 → 492 M with one
malloc fewer (the 256 KB staged input is made on the first compressed encrypted entry, not a stored one). `ZipDecoder.swift`
572 → 421 lines. Record and table: [BytesCompression/RESULTS.md](../../BytesCompression/RESULTS.md) (2026-11-23,
later).

## 2026-11-23: safe APIs where they're free (baselines `safe-arch-before` → `safe-arch-after`, M1 Max, under load)

The survey's "safe now at no cost" list (Writeups/Library-Survey-2026-11-23.md, "Unsafe code") had three NativeZip
items; one applied. Lines with `unsafe` in the sources: 111 → 108.

- **The LZMA header** (`ZipDecoder.lzmaFormat`): one span over the pending input, then checked little-endian loads of
  the properties size, byte, and dictionary size after the 9-byte guard. NativeZip's release object is byte-identical to
  HEAD's (`cmp`): the checks fold.
- **The decoder's two buffers stay raw allocations**, not `UniqueArray`: their chunks are handed between a decode task
  and a write task across suspensions (`Chunk`, `ChunkHandoff`), so a `UniqueArray` would only move the `unsafe` to a
  pointer taken out of its span's closure. That needs spans held across tasks (the survey's feature list).
- **`nunzip`'s standard-output write stays**: `FileDescriptor` (swift-system 1.9) still has no span-taking `write`, so
  `Darwin.write` with the span's pointer is the one line.

| Row | before | after |
|---|---:|---:|
| Parse central directory (2,000 entries) | 4.305 M | 4.305 M |
| Locate 2,000 payloads (0 mallocs) | 3.305 M | 3.299 M |
| Inflate + CRC 2,000 small files: Bytes | 162 M | 162 M |
| Inflate + CRC 32 MB text: Bytes | 147 M | 148 M |
| Inflate + CRC 32 MB text: LZMA | 1,413 M | 1,415 M |
| Inflate + CRC 32 MB text: ZipCrypto | 242 M | 241 M |
| Extract 32 MB text: Bytes | 183 M | 185 M |
| Extract 2,000 small files: Bytes | 2,877 M | 3,045 M, then 2,827 M |
| Extract 2,000 small files (1 worker) | 2,781 M | 3,047 M, then 2,789 M |

The extraction rows' instructions include the kernel's: they read 6–10% more while three packages were benchmarking at
once, and −1.7% and +0.3% run again alone (`safe-arch-after-2`, the same code). Mallocs are unchanged on every row.
Tests: 56 in 12 suites, no warnings.

## 2026-11-21 (later): AppleDouble merged, links' times, decomposed names: Archive Utility's output (baselines `v1-before` → `v1-after`)

Nunarchiver's output was compared with Archive Utility's, item by item (the corpus, the method, and the table by
archive are in Disk/RESULTS.md, same date). Three things in a ZIP's expansion differed, and each is now an
`ExtractionOptions` field:

| Option | Default | What |
|---|---|---|
| `mergesAppleDouble` | on | `._NAME` beside `NAME`, or `__MACOSX/…/._NAME`, isn't extracted: its extended attributes, Finder info, resource fork, and ACL are set on `NAME` (a file or a directory). As Archive Utility, `ditto -x -k`, and macOS's `unzip`. |
| `restoreLinkTimestamps` | off | Symbolic links get their archived times (Archive Utility's; Info-ZIP's `unzip` leaves them). |
| `decomposesNames` | off | Names are written in the file system's decomposed form (`fileSystemRepresentation`), as Archive Utility writes them, instead of the archive's bytes. |

The app sets all three; every ZIP in the comparison then matches Archive Utility in every item (names, types, modes,
times, link targets, contents, extended attributes and their values, ACLs).

**How AppleDouble entries are merged** (`AppleDouble.swift`, `ZipExtractor.readAppleDoubles`): in the planner, with
Disk's attachments, not in a walk afterwards. Before an archive's entries are planned, one scan of their names finds
candidates (a last component starting `._`, 26 bytes to 64 MB); an archive with none pays only that scan. With
candidates, a table of the archive's files and directories by name pairs each with its item; the entry is decoded
(the planner's decoder, as symbolic links are), parsed, and kept as an `XAT` blob and an `ACL` blob (Disk's
`AccessControlListBlob(text:)` for `com.apple.acl.text`). The item is then planned with `attachments: true` and the
blobs added to its token: Disk sets them in its deferred pass (files) and directory pass, in the file system lanes.
Merged entries are taken off the progress totals. Directory entries under `__MACOSX` aren't made.

What isn't merged stays a file: a `._` entry that doesn't parse as AppleDouble, one whose item isn't in the archive
(beside it or under `__MACOSX`), one for a symbolic link. A resource fork for a directory is left out (`setxattr`
refuses it with `EPERM`; the entry's other attributes are set). A `com.apple.quarantine` inside an AppleDouble entry is
left out when the extraction sets its own. Archive Utility refuses an archive with such entries outright ("Error 79");
`ditto -x -k` drops the unmatched ones.

(2026-11-22: a symbolic link's AppleDouble entry is now merged too: its attributes go on the link itself, set without
following it, `com.apple.provenance` included, where `ditto -x -k` drops them. `AppleDoubleTests.leavesWhatItCannotMerge`
expects the merge, `matchesDitto` compares links' attributes with the archived link's, and `restoresALinksAttributes`
checks a hand-made link AppleDouble entry. The tests read trees with Disk's `DiskTestSupport`, which leaves
`com.apple.provenance` out by default: in a session macOS tracks, the kernel puts it on everything made, references
included.)

**Benchmarks** (`v1-before` → `v1-after`, one run each, **under load**): the archives measured have no AppleDouble
entries, so this is the cost of the name scan and the new options' tests. Mallocs and system calls are the firm
numbers; instructions on these rows include the kernel's and move ±10% between runs of unchanged code.

| Benchmark | Mallocs | System calls | Instructions |
|---|---|---|---|
| Extract 20,000 small files | 1,004 → 1,005 | 120 K → 118 K | 23 G → 23 G |
| Extract 20,000 small files, quarantined | 1,006 → 1,006 | 140 K → 139 K | 27 G → 26 G |
| Extract 2,000 small files (1 worker) | 2,297 → 2,297 | 9,367 → 9,359 | 2,703 M → 2,609 M |
| Extract 2,000 small files (8 workers) | 2,435 → 2,435 | 13 K → 13 K | 2,886 M → 2,936 M |
| Extract 2,000 small files: Bytes | 2,659 → 2,659 | 13 K → 13 K | 2,812 M → 2,754 M |
| Extract 32 MB text: Bytes | 116 → 117 | 134 → 134 | 263 M → 262 M |
| Extract 32 MB random | 116 → 117 | 129 → 129 | 51 M → 50 M |
| Extract 8 archives of 64 MB text (one pool) | 371 → 367 | 1,734 → 1,749 | 4,173 M → 4,171 M |

Merging itself, outside the suite (`nunzip`, hyperfine, 5 runs, loaded machine): 2,000 small files, each with one
extended attribute, archived by `ditto -c -k --sequesterRsrc` (4,001 entries, 2,000 of them AppleDouble) against the
same files archived without (`--norsrc`):

| | Wall |
|---|---|
| `nunzip`, no AppleDouble entries | 57 ms |
| `nunzip`, 2,000 merged (decoded during planning, 2,000 `fsetxattr` in the deferred pass) | 84 ms |
| `ditto -x -k`, the same archive | 1,100 ms |

**Tests**: 50 tests in 11 suites (was 46 in 10). New, `AppleDoubleTests`: `ditto`'s four layouts (`--sequesterRsrc`
or not, `--keepParent` or not) of a tree with attributes on files and a directory, Finder info, a 70,000-byte resource
fork, and an ACL, extracted and compared with `ditto -x -k` item by item (every attribute's bytes, the ACL's text);
off, the entries are files; names that only look like AppleDouble, items that aren't there, a link's, and a fork for a
directory; links' times with the option and without. (The trees are listed with `readdir`: Foundation's enumerators
leave `._` files out, so a listing made with one can't show that none is left.)

## 2026-11-21: a quarantine option; the mapping and the handoff shared (baselines `cleanup-before` → `cleanup-after`)

Extraction, parse, locate, and verify rows with the `SyscallCounting` trait. **Times under load**; counts are the firm
numbers.

**New: `ExtractionOptions.quarantine` and `ZipExtractor.extract(…quarantine:…)`** (Disk's `Quarantine`, `nil` by
default as Info-ZIP's `unzip`). It goes to Disk's `DestinationOptions`: the writers set `com.apple.quarantine` on each
file while it's open, and the passes after them on links and directories, including the parents an archive doesn't
list (Disk makes those on the way to their files; it now quarantines them too: Disk/RESULTS.md). The destination
directory itself is left alone. One attribute for the whole extraction (every archive a `ZipExtractor` adds).
The Nunarchiver app passed nothing and walked the tree afterwards on one thread (+0.7 s on an 8,060-entry archive that
expanded in 0.65 s); it passes the archive's quarantine now and the walk is gone.

| Extract 20,000 small files (`cleanup-after`) | Instructions | `Disk syscalls` | Wall (loaded) |
|---|---|---|---|
| plain | 22 G | 81,000 | 510 ms | |
| quarantined | 26 G | 101,000 | 602 ms | |

`quarantinesWhatItExtracts` (an archive with and without directory entries, a read-only file, a symbolic link; through
`ZipArchive.extract` and through a `ZipExtractor` into a subdirectory): every item beneath the destination has the
attribute, the destination doesn't, and modes and contents are as without one.

**Moved out:**

| Was here | Now | Rows that would show a cost (`cleanup-before` → `cleanup-after`) |
|---|---|---|
| `MappedFile` (61 lines) | Disk's `MappedFile` (NativeAEA's `RawMapping` was the same; `stableBuffer` is `buffer`) | Parse central directory 4,293,000 → 4,293,000 instructions, 2,289 mallocs both; Locate 2,000 payloads 3.29 → 3.29 M, 0 mallocs; Verify 2,000 small files 268 → 268 M (Bytes), 252 → 251 M (zlib) |
| `ChunkHandoff` (137 lines on raw `UnsafeContinuation`s) | BytesAsync's `AsyncHandoff<ZipDecoder.Chunk>` | Extract 32 MB text: Bytes 263 → 263 M, 116 mallocs both (the overlapped path: a chunk per MiB through the handoff); 8 archives of 64 MB 4.17 → 4.17 G, 365 → 373 mallocs |
| `pathconf(_PC_CASE_SENSITIVE)` on the destination's path | `Destination.isCaseSensitive` | — |

`Disk syscalls` are identical in every row, and mallocs identical in all but three (8 workers −1, verify with zlib −2,
the 8-archive row +8 of 365: the runtime's own, which varied the same way between earlier runs of one build).
`ZipDecoder.swift` 902 → 768 lines.

**Left here, and why:** `WorkQueue` and `forEachConcurrently` (verification's, typed to a per-worker `ZipDecoder`: one
user); `SourceState.waitUntilWritten` (a bitmap and a checked continuation for an archive that names one path twice:
rare by design); the umask for entries without a mode (ZIP's rule: archived modes exact, defaults less the umask;
Disk's policy is one or the other); making the destination path absolute (one line of caller policy); `ByteReader`
(the benchmarks' reference parser).

**Same output.** `nunzip` built before and after, on two archives of this repository's Bytes sources (231 items; one
with directory entries, one without, links stored as links) and six fixtures (`duplicates`, `symlink`, `unsafe-paths`,
`unicode-path`, `dos-backslash`, `zstd`): every item's type, mode, flags, size, link target, contents, and extended
attributes identical; exit codes the same (1 for `unsafe-paths.zip`, 0 for the rest).

`swift test`: 46 pass (debug); `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: 46 pass. A build
from scratch with tests has no warnings.

## 2026-11-20 (follow-ups): Disk's fixes, workarounds removed (baselines `fu-before` → `fu-sized` → `fu-after`)

Disk made what this package worked around (Disk/RESULTS.md, "follow-ups"). Extraction rows with the `SyscallCounting`
trait (`--filter 'Extract.*'`); `fu-before` from a copy of the tree before these changes, `fu-sized` with every Disk change
and NativeZip's sizing of Disk still in place, `fu-after` with only its writer cap left (below). **Times under load**;
counts are the firm numbers.

**What went** (`ZipContentSource.swift` 325 → 298 lines, `ZipArchive+Extraction.swift` 598 → 576):

- **The tag-to-error table** (`SourceState.record`, `error(tag:)`, and `error(described:)`, which matched the stopping
  failure by its description): `DiskError.source` carries the error now, so failures read `failure.error.sourceError`
  and the extraction throws it as it is. `nunzip` exits as before: 81 for an unsupported method (`ppmd.zip`), 82 with
  no password and with a wrong one (ZipCrypto and AES), 2 for a damaged entry, 0 otherwise (old and new binaries, same
  archives).
- **The check before the last write**, with its extra decode into the other buffer to see the stream's end first: Disk
  finishes a file only after the source returns, so `writeInline` decodes, writes, and checks after the loop, and
  `writeStored` no longer has a separate whole-entry branch. `failsSmallEntriesAfterTheirLastWrite` (stored and
  deflated, the central directory's CRC-32 changed) checks the file is removed and the error is `crcMismatch`, thrown
  and in the failures.
- **Sizing Disk's setup**: the internal `extract(…files:)` overload that set the queue to the file count and one
  large-file slot. Disk now makes writers' scratch, the job ring's pages, and large-file slots only when used. What
  still pays is a cap of one writer per file in `ZipArchive.extract` (3 lines): an idle writer costs its task.

  | Extract 32 MB random (one file) | Instructions | Mallocs | Process syscalls |
  |---|---|---|---|
  | `fu-before` (writers, queue, slots sized) | 51 M | 129 | 131 |
  | `fu-sized` (Disk lazy, sizing kept) | 50 M | 124 | 131 |
  | Disk lazy, nothing sized (24 writers) | 51 M | 263 | 156 |
  | Disk lazy, writers capped at the file count | 51 M | 124 | 131 |
  | `fu-after` (the same, and Disk's buffers made only when used) | 51 M | 116 | 131 |

  So queue and slot sizing no longer pay; 23 idle writers cost about 140 mallocs and 25 process syscalls.
- `record.expected` (the progress totals kept here to call `setExpected`): `ExtractionProgress.addExpected` adds each
  archive's totals and takes skipped entries off.

**Rows** (`fu-before` → `fu-after`):

| Benchmark | Instructions | Mallocs | Process syscalls | `Disk syscalls` |
|---|---|---|---|---|
| Extract 20,000 small files | 23 → 23 G | 21,000 → **1,004** | 123 K → 119 K | 81 K → 81 K |
| Extract 2,000 small files: Bytes | 2,963 → 2,850 M | 4,951 → 2,659 | 14 K → 13 K | 9,294 → 9,294 |
| Extract 2,000 small files (1 worker) | 3,324 → 2,714 M | 4,311 → 2,297 | 9,407 → 9,367 | 9,294 → 9,294 |
| Extract 32 MB text: Bytes | 263 → 262 M | 129 → 116 | 134 → 134 | 49 → 49 |
| Extract 8 archives of 64 MB text (one pool) | 4,180 → 4,173 M | 627 → **360** | 2,071 → 1,716 | 538 → 538 |

- **One allocation per file fewer** (2,000 fewer in every 2,000-file row, 20,000 in the 20,000-file one): the old
  `ZipContentSource.write` boxed itself once per call. `nunzip` on the 2,000-file archive allocated 1,999 boxes of
  `ZipContentSource` (`Tools/runtime-count --who swift_allocObject=x0`; on the new binary that tally crashed lldb), and on
  the 20,000-file archive made 81,922 `swift_allocObject`s before and 61,901 after (−20,021), `malloc` 625 both.
- The 8-archive row (`ZipExtractor`, which can't know the files in advance) lost 270 mallocs and 350 process syscalls of
  Disk's setup: the +248 mallocs the migration cost it are gone.
- Small-file rows' instructions moved −4 to −18%, within these rows' known spread between runs (±10–20%); not claimed.

`swift test`: 45 pass (debug); `BULK_TESTS=1 swift test -c release -Xswiftc -enable-testing`: 45 pass.

## 2026-11-20: writing through Disk (baselines `mig-before` → `mig-after`; A/B `ab-old-4…6` / `ab-same-4…6`, `prog-1…3`)

Extraction now writes through the `Disk` package (`../Disk`, extracted from NativeAEA and this package). **Every time
here was taken under load** (other agents building and benchmarking, load average 9–32): instructions, mallocs, and
call counts are the firm numbers; times are indicative, and the unchanged `Floor` rows moved −14.5% and +1.2% between
the two baselines.

**What moved.** `ZipExtractor` keeps planning (overwrite questions, freshen and update, claims, junk paths,
lowercasing, events) and drives Disk's `Planner`; Disk's writers call a `ContentSource` (`ZipContentSource.swift`):
- Names are cleaned by `EntryPath.sanitize` (Info-ZIP's rules) and checked by `EntryPath(validating:)`; parents not in
  the archive are the planner's implicit directories; freshen and update ask `Destination.existingItem(at:)`.
- Every entry is made relative to the destination's descriptor with `O_NOFOLLOW_ANY | O_RESOLVE_BENEATH`; an existing
  item planning decided to replace is unlinked by Disk (`.replace`), never written through.
- A job names its entry (`ArchiveJob` + index); each writer decodes with its own decoders (by `writerIndex`). Stored
  entries are written from the mapping, whole or in 8 MiB pieces, each checksummed just before it's written; compressed
  ones a 1 MB chunk at a time (`ZipDecoder.beginEntry`/`nextChunk`/`endEntry`, a pull interface replacing
  `decodePipelined`), from 4 MB decoding in a child task while the writer writes the other buffer. The size and CRC-32
  are checked before a file's last bytes are written (Disk closes a file written whole as it writes it); a streamed file
  that fails is removed by Disk.
- A later entry at a path an earlier file holds waits (in its writer) until the earlier one is written, then replaces it:
  archive order, without the old "after the pool" pass. Symbolic links are recorded with Disk at the end of planning
  (so a later entry can still cancel one); Disk makes them after the files, then directories' metadata, deepest first.
- Deleted (Disk owns them): `JobQueue`/`Waiters`, `DirectoryCache`, `FileDescriptor.apply`, `FileJob`/`LinkJob`/
  `DirectoryJob`, `WorkerDecoders`, `FailureLog`, the passes' `forEachConcurrently`, `relativePath`/`isClean`,
  `copyStored`, `contentsPipelined`, `decodePipelined`.

**API.** `ZipExtractor.extract(into:maxConcurrency:stopOnFirstError:progress:_:)` takes the destination, and
`add(_:entries:into:options:)` (now `async`) a subdirectory inside it: Disk extracts into one destination, opened once.
`ExtractionOptions.maxConcurrency` is optional (default: Disk's, one writer per performance core with a quarter of them
in file system calls); `ExtractionOptions.progress` and `extract(…progress:)` take Disk's `ExtractionProgress`, its
totals set from the central directory before anything is written (skipped entries come off them again). File system
failures are `DiskError`s; a decoder's failure keeps its `ZipError`.

**Sizing Disk for one archive.** Disk makes every writer's scratch, 128 large-file slots, and a 16,384-job ring when an
extraction starts. For one 32 MB entry with 24 writers that was 1,029 mallocs against 264, 478 process syscalls against
140, and 59 M instructions against 51 M (`Extract 32 MB random`). `ZipArchive.extract` now uses no more writers than
files, a queue no longer than the files (64 to 16,384), and one large-file slot (nothing is planned in pieces): 129
mallocs, 131 syscalls, 50 M instructions. `ZipExtractor` can't know the counts in advance (24 writers, 16,384 jobs):
the 8-archive row keeps +12 M instructions (+0.3%) and +248 mallocs of setup.

| Benchmark (p50) | Instructions | Mallocs | Process syscalls | Time (under load) |
|---|---|---|---|---|
| Extract 20,000 small files | 24 → 23 G | 103 K → 21 K | 82 K → 123 K | 598 → 534 ms |
| Extract 8 archives of 64 MB text (one pool) | 4,169 → 4,182 M (+0.3%) | 371 → 619 | 1,636 → 2,047 | 71 → 71 ms |
| Extract 2,000 small files: Bytes | 3,106 → 2,804 M | 15 K → 4.9 K | 9,495 → 14 K | 94 → 66 ms |
| Extract 2,000 small files (1 worker) | 2,661 → 2,691 M | 15 K → 4.3 K | 9,339 → 9,375 | 212 → 179 ms |
| Extract 2,000 small files (8 workers) | 2,953 → 2,854 M | 15 K → 4.5 K | 9,463 → 13 K | 85 → 70 ms |
| Extract 32 MB text: Bytes / zlib / Zstd | 263 / 241 / 402 → 262 / 240 / 401 M | 263 → 129 | 145 → 134 | 14 / 15 / 21 → 14 / 15 / 20 ms |
| Extract 32 MB random (stored) | 51 → 50 M | 264 → 129 | 140 → 131 | 3.9 → 3.8 ms |
| Inflate + CRC, Verify (controls) | ±0.7% | — | — | — |

Single small-file rows move ±10–20% in instructions between runs here (the kernel's share), so they were also
compared **interleaved with an identical harness** (git HEAD's library against this one, three rounds each, p0):
1 worker 2,771 / 2,918 / 2,790 M old against 2,675 / 2,707 / 2,661 M new (−3 to −7% every round); 20,000 files
23 / 23 / 24 G against 23 / 24 / 23 G; 2,000 files on all writers 2,814 / 2,923 / 2,941 against 2,889 / 2,964 /
2,928 M (−0.4 to +2.7%). (An earlier interleaved run, `ab-old-1…3` against `ab-new-1…3`, used this package's own
benchmark file for the new side and read +2–8%: the harnesses differed, not the libraries.)

**End to end** (`nunzip`, hyperfine, old and new binaries alternated for three rounds, minimum / median; load 5–15):

| Job | Old | New | Instructions (median) |
|---|---|---|---|
| 20,000 files of 1–8 KB (step15: 542 ms) | 542 / 548, 555 / 592, 545 / 557 ms | **514 / 537, 515 / 528, 502 / 515 ms** | 20.5 → 20.1–20.3 G |
| 8 archives of one 64 MB text file (step15: 73 ms) | 66 / 113, 66 / 67, 65 / 68 ms | 66 / 111, 67 / 70, 65 / 69 ms | 4,232 → 4,244 M |

`nunzip --jobs 1`, `8`, `24` on the 20,000 files (`/usr/bin/time -l`, three rounds): 19.5–20.0 → 19.1–19.4 G, 20.9–21.4
→ 20.6–21.1 G, 20.9–21.4 → 20.8–21.0 G instructions. The 8-archive job is the one that isn't faster: equal minimums,
medians 1–3 ms higher in two rounds, the +12 M instructions of Disk's setup for 24 writers on the calling task.
Neither a wider file system limit (8, 24) nor 8 writers changed it (68–69 ms minimums, then bimodal under load). A
smaller queue would cost more than it saves: Disk resumes a waiting planner on every pop, a wake-up per file once full.

**System calls per file.** With Disk's `SyscallCounting` trait (`swift package --traits SyscallCounting --scratch-path
.build-syscalls --disable-sandbox benchmark`, baseline `mig-syscalls`), Disk makes **4 calls per file** (`openat`,
`pwrite`, `fsetattrlist`, `close`) plus 2–5 per directory: 9,294 for 2,000 files and 321 directories, 81,000 for
20,000 files and 201 directories, 48–49 for one 32 MB file (`pwrite`s of 1 MB chunks or 8 MiB pieces), 538 for the
8 archives. The old writer made the same four (`open`, `write`, `fsetattrlist`, `close`, and `mkdir` per directory).
The process's count (package-benchmark's `.syscalls`) rose by about 2 per file with all writers (82 K → 123 K for
20,000 files) and not at all with one (9,339 → 9,375): thread parking and waking around Disk's file system limit
(24 writers, 6 in calls at once, where the old pool ran 8 small-file workers with no limit), not file system work.

**Progress** (`prog-1…3`, interleaved rounds, p0): `Extract 32 MB text: Bytes` 262 M with and without in every round
(one relaxed add per 1 MB chunk); 2,000 files, 1 worker, 2,548 / 2,539 / 2,554 M without against 2,559 / 2,520 /
2,626 M with; 20,000 files 22–23 G both. Nothing measurable: one relaxed add per file against about 1.2 M
instructions of kernel work.

**Same trees.** `InfoZIPComparisonTests` extracts an archive `/usr/bin/zip` makes (nested and read-only directories,
setuid and private modes, links, a 5 MB compressible file, a 9 MB stored one) with `/usr/bin/unzip` and NativeZip, with
no flags, `-K`, `-LL`, and `-X`, and compares every item's type, mode, size, contents, modification time, and link
target. By hand, `nunzip` before and after gave the same trees and exit codes as each other on 22 cases (the rich
archive with `-j -D -K -L -LL -X -n -f -u -C`, the format fixtures, encrypted ones with `-P`), and the same output and
exit codes for unsupported methods (81), wrong and missing passwords (82), several archives by wildcard, and existing
files without a terminal. Where both differ from Info-ZIP's `unzip` they did before: `-j` with a link (unzip fails),
`-n`/`-f`/`-u` restoring directory times, Unicode names (unzip folds `café` to `cafe`), MS-DOS hosts' modes, bzip2
(this `unzip` lacks it), and the warning exit code for prepended data.

## 2026-11-19: M1 Max against M3 Ultra (baselines `d2-zip2` → `m1max`)

> Later the same day the benchmark file was reworked for runtime: the three `Open + extract …` benchmarks were removed
> (each `Extract …` sample already opens the archive; they differed by ~0.2 ms of parsing, which `Parse central
> directory` measures; `Extract 2,000 small files: Bytes` is the equivalent row), CRC-32 inputs are made once in setup,
> and iteration counts changed. The rows below are from the old settings.

Every package's benchmarks were re-run on a new machine, an M1 Max. Same macOS (27.2 / 27.2.1) and
compiler (Swift 6.4.4, Xcode 27.3); what differs is the hardware:

| | M3 Ultra (`d2-zip2`, 2026-11-18) | M1 Max (`m1max`) |
|---|---|---|
| Cores | 24 P + 8 E (`activeProcessorCount` 32) | 8 P + 2 E (10) |
| P-core clock | ~4.05 GHz | ~3.23 GHz (1.25x lower) |
| Memory | 256 GB, 819 GB/s | 64 GB, 400 GB/s |
| P-cluster L2 | not measured | 12 MB |

Method: one full run, `swift package --disable-sandbox benchmark baseline update m1max --no-progress`, nothing else
benchmarking. `corespotlightd` used about one core during the Bytes runs on this machine (indexing new files; it
couldn't be stopped), so treat the parallel rows with extra care. The `d2-zip2` baseline was taken at a slightly
earlier commit than HEAD, so Instructions is the check that both machines ran the same code. Times are the
framework's p50, many rounded to 1 ms (an 18 ms row is ±3%): small ratios below mean little. Ratios are M1 Max time
over M3 Ultra time (above 1 = slower; the clock alone is 1.25). Output goes to `NSTemporaryDirectory()` on each
machine's internal SSD (different SSDs; not measured separately).

### Headline

Geometric mean of the time ratio over the 40 timed benchmarks: **1.34**. By kind:

| Kind | n | Geomean | Range |
|---|---|---|---|
| Single-threaded decode, CRC (in cache), parse, locate | 21 | **1.30** | 1.17–1.50 |
| Extraction and file-system floors (default, 1–8 workers, 32 MB entries) | 15 | 1.28 | 1.08–1.66 |
| CRC-32 over 32 MB (idle re-run `m1max-2`; the first run was disturbed, see below) | 2 | 1.19 | 1.08–1.32 |
| Parallel verify | 2 | 1.74 | 1.72–1.76 |

Same-code check: 21 of 40 benchmarks have identical instruction counts (as the baselines report them), 8 more
differ by less than 2%, and 11 differ by more (listed below). The 29 within 2% have a geomean of 1.34; the 11 have 1.36,
so they are not far from the rest, but their ratio is not a hardware ratio alone.

### Main benchmarks

| Benchmark | M3 Ultra | M1 Max | Ratio | Instructions (M3 → M1 Max) |
|---|---|---|---|---|
| Parse central directory (2,000 entries) | 189 µs | 253 µs | 1.34 | 4.30 M → 4.28 M |
| Locate 2,000 payloads | 188 µs | 244 µs | 1.30 | 3.29 M → 3.29 M |
| Inflate + CRC 32 MB text (Bytes / zlib) | 13 / 13 ms | 17 / 18 ms | 1.31 / 1.38 | 240 M / 218 M, identical |
| Inflate + CRC 32 MB raster (Bytes / zlib) | 9.3 / 11 ms | 12 / 13 ms | 1.29 / 1.18 | 138 M / 91 M, identical |
| Inflate + CRC 2,000 small files (Bytes / zlib) | 14 / 16 ms | 18 / 20 ms | 1.29 / 1.25 | 232 M / 214 M, identical |
| Zstd + CRC 32 MB text / raster | 18 / 10 ms | 27 / 13 ms | 1.50 / 1.30 | 379 M / 141 M, identical |
| Stored + CRC 32 MB random (Bytes / zlib) | 2.1 / 2.5 ms | 3.1 / 3.6 ms | 1.46 / 1.46 | 29 M / 31 M, identical |
| CRC-32 64 B (Bytes / zlib) | 2.8 / 6.4 ms | 3.3 / 7.5 ms | 1.19 / 1.17 | 46 M / 59 M, identical |
| CRC-32 1 KB (Bytes / zlib) | 0.54 / 1.4 ms | 0.67 / 1.7 ms | 1.25 / 1.18 | 14 M / 16 M, identical |
| CRC-32 256 KB, in cache (Bytes / zlib) | 0.45 / 0.80 ms | 0.56 / 1.1 ms | 1.25 / 1.34 | 11 M / 13 M, identical |
| CRC-32 32 MB (Bytes / zlib), re-run `m1max-2` | 0.57 / 0.84 ms | 0.62 / 1.1 ms | **1.08 / 1.32** (first run: 2.38 / 1.72, disturbed) | 10 M / 13 M, identical |
| Extract 32 MB text (Bytes / zlib / Zstd) | 14 / 15 / 20 ms | 17 / 18 / 27 ms | 1.21 / 1.20 / 1.35 | 263 M / 241 M / 402 M, −0.4% / −0.4% / 0 |
| Extract 32 MB random | 3.8 ms | 4.9 ms | 1.28 | 51 M, identical |
| Extract 2,000 small files, default workers (Bytes / zlib) | 71 / 73 ms | 83 / 83 ms | 1.17 / 1.14 | 2,871 M → 3,345 M (+16.5%); 2,888 M → 3,211 M (+11.2%) |
| Open + extract 2,000 small files | 72 ms | 79 ms | 1.10 | 2,888 M → 3,202 M (+10.9%) |
| Floor: create + write 2,000 files | 133 ms | 201 ms | 1.51 | 1,832 M → 2,456 M (+34.1%) |
| Floor: via `openat` | 123 ms | 171 ms | 1.39 | 1,753 M → 2,008 M (+14.5%) |
| Verify 2,000 small files (parallel) (Bytes / zlib) | 2.7 / 2.7 ms | 4.6 / 4.8 ms | 1.72 / 1.76 | 274 M → 261 M (−4.7%); 256 M → 243 M (−5.1%) |

### Instruction counts that differ by more than 2% (11)

All are file-system or parallel rows. Not one of the decode, CRC, parse, or locate rows differs.

| Benchmark | M3 → M1 Max |
|---|---|
| Extract 2,000 small files (1 worker) | 2,672 M → 3,116 M (+16.6%) |
| Extract 2,000 small files (2 workers) | 2,707 M → 2,955 M (+9.2%) |
| Extract 2,000 small files (4 workers) | 2,712 M → 3,349 M (+23.5%) |
| Extract 2,000 small files (8 workers) | 2,936 M → 3,257 M (+10.9%) |
| Extract 2,000 small files: Bytes | 2,871 M → 3,345 M (+16.5%) |
| Extract 2,000 small files: zlib | 2,888 M → 3,211 M (+11.2%) |
| Open + extract 2,000 small files | 2,888 M → 3,202 M (+10.9%) |
| Floor: create + write 2,000 files (no decoding) | 1,832 M → 2,456 M (+34.1%) |
| Floor: create + write 2,000 files via openat | 1,753 M → 2,008 M (+14.5%) |
| Verify 2,000 small files (parallel): Bytes | 274 M → 261 M (−4.7%) |
| Verify 2,000 small files (parallel): zlib | 256 M → 243 M (−5.1%) |

What the names and code say, no more: the nine rows that create 2,000 small files all cost more instructions on
the M1 Max, including the two "Floor" rows, which are one thread opening, writing, and closing 2,000 files with no
decoding. So the extra instructions are in the file-creation path, not the codecs (whose rows are identical), and not
in worker contention (the Floor rows and the 1-worker row have none: +34.1%, +14.5%, +16.6%). The Floor loop's
~1 M instructions a file (1,832 M over 2,000 files) is far more than the user-side code, so the metric evidently
counts the kernel's side of the system calls (inference). Why the kernel runs more instructions on the M1 Max (a
different SSD and its driver path, or APFS behaving differently at this speed) and why 4 workers is the largest
(+23.5%) were not investigated. The two Verify rows go the other way (fewer instructions on the M1 Max) and also
differ in mallocs (below): they spread over `activeProcessorCount` workers, 32 on the M3 Ultra and 10 on the M1 Max,
which is consistent with per-worker setup, not investigated. Wall-clock ratios for these 11 are not hardware-only.

Mallocs: identical except in the rows that start a worker per core: the 32 MB extracts go 271–275 → 131–135 (−51%),
and Verify 449 / 545 → 125 / 155 (−72%). Those rows use the default `maxConcurrency`, the processor count, so they
start 32 workers on the M3 Ultra and 10 on the M1 Max (fact from `ZipArchive+Extraction.swift`); that per-worker
allocation scales with it is the consistent reading, not checked.

### Observations

Measured:

- **Single-threaded work is a uniform 1.17–1.50 slower, geomean 1.30**: decoding (Bytes and zlib), CRC in cache,
  parsing, locating. 1.25 is the clock, so about 4% more per clock on the M3 Ultra. Within the group the spread is
  larger than rounding for a few rows: Stored + CRC 1.46 (both backends), Zstd text 1.50, parse with the original
  `ByteReader` 1.44. Interpretation, not checked: these touch more memory per instruction than the rest.
- **CRC-32 over 32 MB: 1.08 (Bytes), 1.32 (zlib) in the idle re-run `m1max-2`.** The first run (`m1max`) measured
  2.38 and 1.72 (1,354 and 1,445 µs) while `corespotlightd` and `mediaanalysisd` were using the machine; memory-bound
  work is the most sensitive to that. Re-run on an idle machine Bytes took 616 µs (53 GB/s; the M3 Ultra
  569 µs, 59 GB/s), and a standalone probe of `CRC32.checksum` on 32 MB measured 58 GB/s, 4–8 MB 62 GB/s: the
  PMULL fold is not memory-bound on one M1 Max core at this size. (An earlier reading of this row as a one-core
  memory bandwidth gap was wrong.) Every other row reproduced within 1% (geomean 0.988 over 40 rows, 5 rows beyond
  ±10%: the file-creation floors, +15% to +29%, and open + extract +10%).
- **Small-file extraction scales differently with workers** (extract 2,000 small files, ms):

  | Workers | 1 | 2 | 4 | 8 |
  |---|---|---|---|---|
  | M3 Ultra | 192 | 104 | 64 | 75 |
  | M1 Max | 255 | 138 | 106 | 81 |
  | Ratio | 1.33 | 1.33 | 1.66 | 1.08 |
  | Speedup over 1 worker (M3 / M1 Max) | | 1.85 / 1.85 | 3.00 / 2.41 | 2.56 / 3.15 |

  On the M3 Ultra the fastest is 4 workers and 8 is 17% slower (the APFS contention step2 and AGENTS.md describe).
  On the M1 Max 8 is fastest and 4 is still 31% slower than 8, so no peak shows up by 8; the default
  (`fileCreationWidth` 8) is the best of the four on this machine too. At 8 the two machines are 1.08 apart: the M3
  Ultra is at its contended end, the M1 Max isn't there yet. With instruction counts differing in all four rows, treat
  the 4-worker point (1.66) with the most care.
- **The single-thread file-creation floor has one of the highest ratios** (above the 1.30 decode group): Floor create + write
  1.51 (+34% instructions), `openat` 1.39, against 1.10–1.17 for whole extractions at the default workers (8 on
  both). So the M1 Max loses more on one thread's system calls than on the full pool, where, as measured, the
  M3 Ultra is the one contending. Floor times are 66 µs a file on the M3 Ultra, 100 µs on the M1 Max.
- **Parallel verify 1.72–1.76** (decode of 2,000 small files over `activeProcessorCount` workers: 32 and 10). The
  serial equivalent (Inflate + CRC 2,000 small files, Bytes) takes 14 and 18 ms: the parallel run is 5.3x faster than
  it on 32 workers and 3.9x on 10 (rounded inputs, ±10%). The ratio sits between the per-core ratio (1.3) and the
  core ratio (24 P / 8 P = 3.0). Interpretation: with 2.7 to 4.6 ms of wall time a fixed task-start and join cost
  matters; not measured.
- **Large entries**: Extract 32 MB text and random are 1.20–1.35 and Open + extract the same: one big entry is a
  pipelined decode and write and tracks the single-core ratio.

Not done: no per-machine syscall counts (`Tools/runtime-count`, System Call Trace) to explain the instruction
differences; no run with `maxConcurrency` pinned to the same value on both machines for Verify and the 32 MB extracts;
the 1 ms rounding of the larger rows limits every ratio above to about ±5%.

## baseline — the code before any performance work

`OutputFilter` (Compression.framework) decoding with a new 1 MB buffer + `Data` per chunk, `FileManager`
for attributes and existence checks, `mkdir` for every path component of every file, all serial.

| Benchmark | Wall | Instructions | Mallocs |
|---|---|---|---|
| Parse central directory (2,000 entries) | 287 µs | 6.1 M | 2,290 |
| Inflate + CRC 32 MB text | 33 ms | 359 M | 48 |
| Stored + CRC 32 MB random | 5.5 ms | 62 M | 41 |
| Inflate + CRC 2,000 small files | 48 ms | 470 M | 18 K |
| Extract 2,000 small files | 306 ms | 4,012 M | 129 K |
| Extract 32 MB text | 37 ms | 382 M | 146 |
| Extract 32 MB random | 8.4 ms | 84 M | 139 |

## step1 — zlib decoder, zero-allocation decoding, cheaper filesystem work, parallel workers

- `ZipDecoder`: reusable zlib `inflate` state (`inflateReset` per entry) and a single 1 MB output buffer,
  handing out `RawSpan`s. zlib inflate measured 2.3x faster than Compression's (`Backend:` benchmark: 30 ms
  vs ~13 ms for the same 32 MB payload).
- Output callback takes `RawSpan` instead of `Data`; stored entries are passed straight from the mapped archive.
- `DirectoryCache` (one `mkdir` per directory per extraction), `fchmod`/`futimens` on the open descriptor
  instead of `FileManager.setAttributes`, `FilePath.stat` only when the overwrite policy needs it.
- Files extracted by a pool of child tasks (`withThrowingDiscardingTaskGroup` + atomic work queue,
  largest first), one decoder per worker.

| Benchmark | Wall | Instructions | Mallocs |
|---|---|---|---|
| Parse central directory (2,000 entries) | 295 µs (+3%) | 6.1 M | 2,290 |
| Inflate + CRC 32 MB text | 14 ms (−58%) | 218 M (−39%) | 1 |
| Stored + CRC 32 MB random | 2.6 ms (−52%) | 31 M (−50%) | 0 |
| Inflate + CRC 2,000 small files | 15 ms (−69%) | 217 M (−54%) | 0 |
| Extract 2,000 small files (32 workers) | 333 ms (**+9%**) | 5,490 M (+37%) | 14 K (−89%) |
| Extract 2,000 small files (1 worker) | 230 ms (−25%) | 3,020 M (−25%) | 14 K (−89%) |
| Extract 32 MB text | 17 ms (−54%) | 239 M (−37%) | 44 |
| Extract 32 MB random | 5.7 ms (−32%) | 51 M (−39%) | 44 |

Finding: parallel small-file extraction used 1.75 s of CPU for 333 ms of wall time — 32 workers creating
files in the same directories contend in the kernel. Serial is faster. Next: find the right width.

### Width experiment (2,000 small files, step1 code)

| Workers | 1 | 2 | 4 | 8 | 32 |
|---|---|---|---|---|---|
| Wall | 215 ms | 152 ms | 113 ms | 106 ms | 311 ms |
| CPU | 215 ms | 263 ms | 327 ms | 490 ms | 1,637 ms |

Floor (`Floor: create + write 2,000 files`, raw `open`/`write`/`close`, no decoding, 1 thread): 167 ms,
~1 M kernel instructions per file. Claiming contiguous archive-order batches (so workers stay in
different directories) changed nothing (8 workers: 110 ms), so the contention is filesystem-wide,
not per directory; reverted.

## step2 — cap file-creation width at 8 (plus one worker per ≥ 1 MB entry beyond that)

| Benchmark | Wall | Instructions | CPU |
|---|---|---|---|
| Extract 2,000 small files | 102 ms (−69% vs step1, **−67% vs baseline**) | 3,253 M | 483 ms |
| Extract 2,000 small files (1 worker) | 250 ms (noise: ±10% run to run) | 2,991 M | 250 ms |
| Verify 2,000 small files (parallel, 32 workers) | 4.8 ms (vs 15 ms serial) | 288 M | 25 ms |

Everything else unchanged within noise.

## step3 — own `mmap` (`MappedFile`) and pipelined writes for large deflated entries

- `MappedFile` replaces `Data(contentsOf:options: .alwaysMapped)`: a `Sendable` class owning the mapping,
  exposing `bytes: RawSpan` (`@_lifetime(borrow self)`) and a stable pointer for async decode loops.
- `ZipDecoder.inflatePipelined`: two 1 MB buffers; chunk N is written in a child task
  (`withThrowingTaskGroup`) while chunk N+1 inflates. Used for deflated entries ≥ 4 MB.

| Benchmark | step2 | step3 |
|---|---|---|
| Extract 32 MB text | 17 ms | 15 ms (−12%) |
| Extract 32 MB random | 6.2 ms | 4.3 ms (−31%, from the mapping change) |

## step4 — no per-entry allocations; `sending` instead of `@unchecked Sendable`

- A local func passed as a closure boxed its captured `crc`/`written` vars on the heap: 2 mallocs per
  entry. Closure literals keep them on the stack.
- The pipelined `Chunk` is no longer `@unchecked Sendable`; it's sent to exactly one child task, with
  the single opt-out (`nonisolated(unsafe) let`) at the send site, since it points into the decoder's buffer.

| Benchmark | step3 | step4 |
|---|---|---|
| Inflate + CRC 2,000 small files | 4,001 mallocs | **1** (the harness's own) |
| Inflate + CRC 32 MB text | 3 mallocs | 1 |
| Stored + CRC 32 MB random | 3 mallocs | 1 |

Times unchanged (allocation was never the bottleneck there; now it's provably absent).

### Experiments that didn't pay off

- `openat` relative to cached directory descriptors (skip absolute-path resolution): floor 142 → 133 ms
  (−6%). Path lookup isn't where the time goes; file creation is. Not adopted.
- `@inlinable` on the public entry points (`contents(of:using:_:)`, `contents(of:_:)`, `isEncrypted`):
  removing it changed instructions by < 0.3% and wall time within noise, because each call does a whole
  entry's work. Kept (no cost), but not pushed deeper: that would expose zlib/parsing internals as
  `@usableFromInline` for no measured gain.

## Benchmark summary: baseline → step4

| Benchmark | baseline | step4 | Change |
|---|---|---|---|
| Extract 2,000 small files | 306 ms | 105 ms | −66% |
| Extract 32 MB text | 37 ms | 15 ms | −59% |
| Extract 32 MB random | 8.4 ms | 4.3 ms | −49% |
| Inflate + CRC 32 MB text | 33 ms | 14 ms | −58% |
| Inflate + CRC 2,000 small files | 48 ms / 18 K mallocs | 15 ms / 0 per entry | −69% |
| Stored + CRC 32 MB random | 5.5 ms | 2.7 ms | −50% |
| Extract 2,000 small files: mallocs | 129 K | 14 K | −89% |

## End-to-end CLI comparison (hyperfine, 5 runs, warm cache)

Same archives as the first comparison: SDK headers (3,460 files → 7.4 MB), 188 MB text (→ 30 MB),
200 MB random (stored). `nunzip` before = the pre-optimization release build.

| Job | unzip | ditto | nunzip before | nunzip now | now vs before | now vs unzip |
|---|---|---|---|---|---|---|
| Extract headers.zip | 564 ms | 771 ms | 492 ms | **150 ms** | 3.3x | 3.8x |
| Extract text.zip | 802 ms | 119 ms | 200 ms | **106 ms** | 1.9x | 7.6x |
| Extract random.zip | 763 ms | 45 ms | 69 ms | **39 ms** | 1.8x | 19.7x |
| Test headers.zip (`-t`) | 158 ms | — | 83 ms | **15 ms** | 5.4x | 10.2x |
| Test text.zip (`-t`) | 770 ms | — | 184 ms | **99 ms** | 1.9x | 7.8x |
| Test random.zip (`-t`) | 739 ms | — | 46 ms | **28 ms** | 1.6x | 26.1x |

`nunzip` is now faster than `ditto` on all three (it was 1.6x slower on the large files).

## step5: parsing with the Bytes package (`../Bytes`)

`ByteReader` replaced by `Bytes` for the central directory, EOCD/ZIP64 records, and local headers:
fixed-size headers are read as sub-cursors (one bounds check per record instead of one per field),
signatures are `Byte4` literals, and the EOCD search uses `lastByteOffset(of:)` (16-byte SIMD). The
original parser is kept in `ZipArchive+ByteReaderParsing.swift`, public (behind `@_spi(Benchmarking)` until 2026-11-25), so the two
run side by side; the benchmark setup checks they produce identical entries and payload ranges for every
fixture. Baselines: `pre-bytes` (fresh run of step4 code) and `bytes`.

| Benchmark (same run) | ByteReader | Bytes | Change |
|---|---|---|---|
| Parse central directory (2,000 entries, includes `String` names and `Date`s) | 279 µs, 5,861 K instr | 238 µs, 4,960 K instr | −15% |
| Locate 2,000 payloads (local headers) | 207 µs, 3,592 K instr | 202 µs, 3,396 K instr | −5% instr |

Decoding, CRC, and verification are unchanged (they don't parse). Extraction moved within its usual
run-to-run noise (±20%: the two `Floor:` benchmarks, which don't parse at all, moved −9% and −12% between
the same two runs); the ~50 µs saved per archive open is far below that. CLI regression archives behave as
before (Info-ZIP-identical trees; slip, absolute path, bad CRC, truncated, and non-zip inputs rejected).

## step6: DEFLATE decoding with Bytes (`Inflater`), against zlib

`Inflater` (Sources/NativeZip/Inflater.swift) is a DEFLATE decoder written with `Bytes`: block headers are
`Bit`/`Crumb`/`Bits<5>`/`Nibble` fields read from a `BitBuffer`, stored-block lengths are `Byte2`s with
`expect` for NLEN, Huffman tables are built by `HuffmanTable.build` with DEFLATE-specific packed entries,
and matches are `BytesWriter.copy(fromDistance:count:allowingOverrun:)`. `ZipDecoder(backend:)` picks it
(the default) or zlib, which stays for comparison (`nunzip --zlib`, `ExtractionOptions.backend`). Baseline
`bytes-inflate`.

| Benchmark (same run, p50) | Bytes | zlib |
|---|---|---|
| Inflate + CRC 32 MB text | 13 ms, 0 mallocs | 14 ms, 1 malloc |
| Inflate + CRC 2,000 small files | 14 ms, 0 mallocs | 15 ms, 1 malloc |
| Verify 2,000 small files (parallel) | 4.70 ms (a later run: 4.72) | 5.01 ms (a later run: 4.71) |
| Extract 32 MB text | 15 ms | 15 ms |
| Extract 2,000 small files | within noise (127–161 ms, both) | |

By stream shape (`swift test -c release --filter PerfProbe`): literal-heavy data ties, default-level text
and fixed-code blocks are ~4% faster, long runs (distance-1 matches) 3.5x faster, stored blocks equal.
CLI (hyperfine, Bytes vs zlib): 320 MB text 148 vs 144 ms serial, 23.1 vs 22.5 ms parallel (noise);
20,000 small files 172 vs 176 ms serial, 51.9 vs 53.2 ms parallel.

Correctness: round trips of zlib output at every level and strategy, a 20,000-case mutation differential
against zlib (same output or both reject), and malformed streams.

### How it got from 2x slower to faster

The first version was 2x slower than zlib. In order of payoff:

1. **Inlining.** `@inline(__always)` is a hint, and the inliner refused it for the match copy ("not
   profitable", cost 263 against benefit 45); the call took the writer by address, which put it in memory for
   the whole loop. Splitting the decoder into small functions with their own local `BitBuffer` and
   `BytesWriter`, and marking the hot `Bytes` APIs `@inline(always)` (SE-0496, guaranteed), kept both in
   registers. `BitBuffer.init` had to be always-inlined too, so a literal bit order folds to a constant.
2. **Register-only refill.** The slow refill (near the end) took the fields `inout`, which kept them in
   memory on the fast path too; it now takes and returns values. Shift counts use `truncatingIfNeeded`,
   removing sign checks.
3. **libdeflate's table builder**: table building was 11% of small-file time. Codes are visited in
   canonical order with the bit-reversed code incremented directly, only the first `2^length` root entries
   are written, and they're doubled with `memcpy` at each longer length. Now `HuffmanTable.build` in Bytes.
4. **Shortening the critical path.** The next symbol's entry is looked up before the current one is used;
   the root lookup happens before the refill (11 bits are always buffered) and only the subtable step after
   it; after a length code, the distance is decoded from the bits already buffered while the refill and the
   match copy proceed. `totalBits` is masked to 6 bits in the entry so ARM's `lsr` takes the raw entry.
5. **Overrun copies.** Matches copy 16 bytes at a time (8 for distances under 16) and may write up to 32
   bytes past their end, kept free by the loop condition; distance 1 is a `memset`.

Tried and reverted: 8-byte steps for all distances, unrolled byte copies, exact copies for distances
under 32, decoding literal pairs from a combined table (small files 14 → 23 ms: building it costs more than
it saves on short blocks), an adaptive literal-run loop, and gathering literals into a word store.

## step7: safe constructs (baselines `pre-safety` → `safe-final`, `bytes` → `safe-parse`)

- **Inflater tables** moved from a raw allocation to a `[UInt32]` read through `Span`s. Every lookup is
  bounds-checked; `decodeSymbols` states the tables' sizes once (`precondition`), after which the masked
  root lookups' checks fold. Instruction counts identical (small files 238 → 239 M, 32 MB text 249 → 249 M).
- **Output** reaches the inflater as a `MutableRawSpan` rather than a buffer pointer. `ZipDecoder` creates it
  from its own buffers, which stay raw allocations: the pipelined path sends chunks of them to child tasks.
- **The code-length table and the table builder** are `Bytes`' `HuffmanTable`, now safe throughout.
- **`BitBuffer`'s refill load** stays unchecked: checked, DEFLATE took 10% more instructions.
- **Zip fields with Bytes' bit-field APIs**: the DOS date and time (`date[Bits<7>.self, at: 9]` …), the Unix
  mode (`attributes[bits: 16..<32]`), the directory attribute (`[bit: 4]`), and the host OS
  (`versionMadeBy[Byte.self, at: 8]`); saturation tests compare against `UInt16.max`/`UInt32.max`. Parsing
  the central directory is 1% fewer instructions (4,907 vs 4,960 K). `ZipEntry.isEncrypted` keeps its mask:
  it's public and inlinable, and `Bytes` is imported `internal`.
- **Remaining `unsafe`** has comments saying why: `mmap`/`munmap` (`MappedFile`), zlib's and
  Compression's C APIs, `symlink`/`mkdir`/`futimens`/`fnmatch`, System's buffer-pointer `writeAll`,
  `Data`'s buffer-pointer append, and the pipelined decoder's cross-task chunks.

## step8: native CRC-32 for the Bytes backend (baseline `native-crc`)

Entry verification uses each backend's own CRC: `Bytes`' `CRC32` with the `Bytes` decoder, zlib's
`crc32_z` with zlib's, so each backend is measured whole (`ZipDecoder.crc32(_:_:backend:)`, static so it
can run inside `inflate`'s callbacks). Stored entries follow the decoder's backend too. Direct
comparisons are `CRC-32 <size>: Bytes / zlib` and `Stored + CRC 32 MB random: Bytes / zlib`.

| Benchmark (p50) | Bytes | zlib |
|---|---|---|
| CRC-32 32 MB | 532 µs (63 GB/s) | 888 µs (38 GB/s) |
| CRC-32 256 KB, in cache (×128) | 460 µs | 833 µs |
| CRC-32 1 KB (×32 K) | 665 µs | 1,279 µs |
| CRC-32 64 B (×512 K) | 3,084 µs | 6,963 µs |
| Stored + CRC 32 MB random | 2.56 ms, 29 M instructions | 2.92 ms, 31 M |
| Inflate + CRC 32 MB text | 12.9 ms | 13.6 ms |
| Inflate + CRC 2,000 small files | 13.9 ms | 14.6 ms |

CRC is about 4% of inflating time, so the decode benchmarks move by less than their noise (instructions
−1%). How `CRC32` works is in Bytes' RESULTS.md.

## step9 (2026-11-09): current Bytes API, verified free (baselines `pre-modern` → `modern`)

Wall-clock times in `pre-modern` and the reruns below were taken while five agents shared the machine.
`modern` was re-run alone afterwards: against `native-crc`, instruction and allocation counts identical,
wall times a median change of 0.0% (at most +7%). Instruction counts, allocation counts, and codegen are
the evidence here. `pre-modern` is the step8 code rebuilt against today's Bytes (compute benchmarks only);
`modern` is the full suite.

**Changes kept**, each checked by disassembling the whole NativeZip object (release, `Tools/loops
--target`) before and after, with addresses and label numbers normalized. With all of them the object is
identical to step8's except for two `try!` line numbers in `Inflater.init`:

- Fixed-size records and the extra-field area are `readSection(byteCount:)` instead of
  `BytesReader(try reader.read(byteCount:))` (EOCD, central directory, directory entry, extra fields,
  local header).
- A stored block's NLEN is checked with `ByteGroup`'s `~`: `try stored.expect(~length)` on the `Byte2`.
- `HuffmanEntry`'s fields are Bytes bit-field subscripts (`raw[bits: 0..<6]`, `raw[Nibble.self, at: 8]`,
  `raw[bits: 16..<32]`), and its kind is the `Kind` enum through `init?(rawBits:)`
  (`Kind(rawBits: raw[Bits<3>.self, at: 12]) ?? .invalid`), so the decode loop switches on `.literal`,
  `.lengthOrDistance`, `.endOfBlock` instead of comparing raw values. Same code: the conversion folds.
- Two strict-memory-safety warnings in release builds fixed (`unsafe` on `UnsafeRawBufferPointer.isEmpty`
  in `ZipDecoder`).

**Tried and reverted:**

- Extra fields with `read(sectionPrefixedBy: Byte2.self, .littleEndian)` under `try?` (a field longer than
  what's left ends the list): central-directory parsing +0.7% instructions (4,891 K → 4,927 K); the
  explicit length check plus `readSection` measured 4,895 K. (Cause not isolated: `read(bytesPrefixedBy:)`
  checks the length twice, and `try?` builds an `Optional<BytesReader>`.)
- `HuffmanEntry.extra` as `bits[bits: codeLength..<totalBits]`: the range's checks can't fold with runtime
  bounds, so `decodeSymbols` grew from 995 to 1,026 lines with two more traps and more spills. Kept the mask
  and shift (an unchecked extract is proposed to Bytes).

| Benchmark (p50) | native-crc | pre-modern | modern |
|---|---|---|---|
| Inflate + CRC 32 MB text: Bytes / zlib, instructions | 247 M / 218 M | 247 M / 218 M | 247 M / 218 M |
| Inflate + CRC 2,000 small files: Bytes / zlib, instructions | 238 M / 214 M | 238 M / 214 M | 238 M / 214 M |
| Inflate + CRC, mallocs: Bytes / zlib | 0 / 1 | 0 / 1 | 0 / 1 |
| Verify 2,000 small files (parallel): Bytes / zlib, instructions | 315 M / 292 M | 315 M / 292 M | 315 M / 292 M |
| Stored + CRC 32 MB random: Bytes / zlib, instructions | 29 M / 31 M | 29 M / 31 M | 29 M / 31 M |
| CRC-32 64 B (×512 K): Bytes / zlib, instructions | — | 51 M / 61 M | 51 M / 61 M |
| CRC-32 32 MB: Bytes / zlib, instructions | — | 10 M / 13 M | 10 M / 13 M |
| Parse central directory (2,000 entries), instructions | 4,907 K (`safe-parse`) | 4,891 K | 4,911 K |
| Locate 2,000 payloads, instructions | 3,394 K (`safe-parse`) | 3,373 K | 3,373 K |
| Extract 32 MB text: Bytes / zlib, instructions | 271 M / 241 M | — | 271 M / 241 M |

The parse rows differ by 0.4% between runs of byte-identical code: they include `String`, `Date`, and
2,289 allocations per iteration, whose instruction counts vary. Times under load (for the record only):
inflating 32 MB of text 15 ms for both backends, CRC-32 Bytes 1.6–2.3x faster than zlib as in step8.

**Static checks of the decoder.** `decodeSymbols` keeps the bit buffer and writer in registers: its only
stack accesses are the prologue and spills around the cold calls. Those calls are: `BitBuffer._refillSlowly` (within 8 bytes
of the input's end), `memset` (distance-1 matches), and 13 throw sites, each calling
`_stdlib_isOSVersionAtLeastOrVariantVersionAtLeast` before `swift_willThrowTypedImpl` (typed throws'
back-deployment check, even with a macOS 27 deployment target; code size only). No retain, release,
allocation, or outlined copy in any Inflater function (`Tools/calls --callee
'swift_retain|swift_release|swift_allocObject|outlined'`).

**Where decode time goes** (`Tools/profile`, `nunzip -t` of a 2 GB text file, Bytes backend, leaf frames
with inlining): the match copy (`BytesWriter.copy`) 21%, literal stores (`BytesWriter.write`) 21%, the
entry-kind dispatch 18% (attributed to `Kind.init(rawValue:)`, now the source line of the compare), the
rest of `decodeSymbols` 16%, the refill (its load 8.5%, the rest 4.6%), masks 5.8%, CRC-32 2.1%, subtable
lookups 1.7%, table building < 1%. zlib's `inflate_fast` isn't symbolicated (system library).

**What bounds it** (`Tools/counters`, `nunzip -t` of 512 MB of text, worker thread):

| | cycles | useful | discarded | processing (back end) | delivery (front end) |
|---|---|---|---|---|---|
| Bytes | 1.70 G | 49% | 20% | 28% (92% of it executing, 1.4% memory misses) | 2.5% |
| zlib | 1.74 G | 41% | 31% | 21% | 7.3% (56% of it fetch bandwidth) |

The Bytes decoder runs 13% more instructions than zlib in 2.5% fewer cycles: it loses less to
mispredicted branches and front-end stalls. What remains is execution-bound (dependent shifts, loads, and
stores of the decode chain), not memory-bound, and the 20% discarded is the data-dependent branch on each
entry's kind, which Huffman decoding can't avoid.

Extraction of 2,000 small files varied ±15% in instructions and ±25% in time across three runs (kernel
contention; the decoder is under 10% of it), so its Bytes-vs-zlib differences in this run are noise.

## step10 (2026-11-09): short-distance matches as runs (baselines `fu3-old-*` → `fu3-new-*`)

Bytes' `copy(fromDistance:count:allowingOverrun:)` copied matches fewer than 8 bytes back a byte at a time,
each byte waiting on the one stored just before it. It now repeats the last `distance` bytes with 16-byte
stores (one load, a pattern built with two multiplies), out of line so the decode loop doesn't carry it
(see `../Bytes/Benchmarks/RESULTS.md`). No NativeZip source changed.

The text fixtures barely have such matches, so the benchmarks gained one that does: **32 MB of pixel runs**
(`Fixtures.raster`: runs of 1–40 identical 2- to 7-byte pixels, the width changing every 4 KB; `zip`
codes each run as one pixel of literals and a match one pixel back). Fixtures are now version 2 (a new
cache directory, regenerated on first use). Interleaved runs of the tree before and after, two rounds:

| Benchmark | Instructions | Time (round 1 / round 2) |
|---|---|---|
| Inflate + CRC 32 MB raster: Bytes | 227 → 141 M (−38%) | 18 → 10.0 / 18 → 9.2 ms (−49%) |
| Inflate + CRC 32 MB raster: zlib | unchanged | 9.8 ms |
| Inflate + CRC 32 MB text: Bytes | +0.0% | 13 ms, unchanged |
| Inflate + CRC 2,000 small files: Bytes | +0.1% | 14–15 ms, unchanged |

On pixel runs the Bytes decoder was 1.8x zlib's time; now it's level with it. The first version inlined the
short-distance path into `decodeSymbols`: the loop grew from 743 to 853 instructions, and text and small
files took 12–14% more instructions. Out of line (with distance 1 back as the inline `memset` it was), the loop is 722 and they're unchanged.

## step11 (2026-11-09): cursors created at their offsets (baselines `pos-old-*` → `pos-new-*`)

`BytesReader(archive, atByteOffset: entry.localHeaderOffset)` instead of a reader and `seek(toByteOffset:
Int(clamping: …))` (5 sites: central directory, EOCD, ZIP64 locator and record, local header; the
`UInt64` offsets go in as they are), and in the inflater `BitBuffer(input, atBitPosition:bitOrder:)` and
`BytesWriter(&output, atByteOffset:)` instead of a reader, `seek(toBitPosition:)`, `BitBuffer(reader)`,
`BytesWriter(output._mutatingExtracting(...))`, and `skip(byteCount:)`.

Whole functions: `decodeSymbols` 789 → 769 instructions, `readBlockHeader` 296 → 265 (shorter throw paths). The Bytes
writer initializer had to be `@inline(__always)`: as an out-of-line call it grew `decodeSymbols` to 891.

| Benchmark | Instructions | Time (rounds 1 / 2) |
|---|---|---|
| Inflate + CRC 32 MB raster: Bytes | 141.1 → 139.4 M (−1.2%) | −1.2% / −1.3% (9.1 ms; zlib 9.9) |
| Inflate + CRC 32 MB text, 2,000 small files: Bytes | −0.0% | unchanged |
| Locate 2,000 payloads | −0.3% | −0.5% / −2.1% |
| Parse central directory (2,000 entries) | −0.0% | −2.5% / −1.3% |

## step12 (2026-11-09): extra fields with `readSectionIfComplete` (baselines `bcd-old-*` → `bcd-new-*`)

The extra-field loop's `size` read, `guard size <= extra.remainingByteCount`, and `readSection(byteCount:)`
became `guard var field = extra.readSectionIfComplete(prefixedBy: Byte2.self, .littleEndian) else { break }`.
It's simpler, but not faster here: parsing the central directory took +0.2% instructions (4.9004 → 4.9096 M,
about 5 per entry) and +1.7% time in both rounds, though the same call measured 14% cheaper than the
hand-written form in Bytes' own benchmark. `readCentralDirectoryEntry` shrank from 488 to 466 instructions.
Bytes' inlined `write(_: RawSpan)` reaches the stored-block copy (`Inflater.decode` 227 → 268
instructions); the inflate benchmarks are unchanged (±0.5%).

## step13 (2026-11-10): Bytes' conveniences (baselines `conv-old-*` → `conv-new-*`)

- `Inflater`: the extra bits with the unchecked `bits.bits(from: codeLength, upTo: totalBits)`, the root
  lookup with `bits.bits(from: 0, upTo: rootBits)`, `BFINAL` with `bits.read(Bool.self)`.
  `decodeSymbols` is the same 769 instructions as before.
  - Not the subtable index: `bits.bits(from: rootBits, upTo: rootBits &+ codeLength)` masks before
    shifting, which needs the sum, and grew `decodeSymbols` by 5 instructions. It keeps the shift-then-mask
    expression, with a comment.
- `ZipArchive`: the extended timestamp with `readSigned(Byte4.self, .littleEndian, as: Int32.self)`.
- `ZipDecoder`: `CRC32.checksum(bytes, continuing:)` (`crc32` 21 → 14 instructions), and
  `output.append(copying: chunk)` for the inflated output.
- Kept: `readSectionIfComplete` for extra fields (it tolerates a truncated last field, as zip readers must;
  Bytes' new `forEachRecord` throws on one), and the strings in `ZipError` (no `located(_:)`).

| Benchmark | Instructions | Time (rounds 1 / 2) |
|---|---|---|
| Parse central directory (2,000 entries) | 4.8938 → 4.8929 M (−0.02%) | −1.5% / −0.8% |
| Locate 2,000 payloads | −0.3% | +0.1% / +0.3% |
| Inflate + CRC (2,000 small files, 32 MB text, 32 MB raster), Bytes | within ±0.03% | −0.7 to −6% |
| The same with zlib, and the original `ByteReader` rows (controls) | within ±0.3% | −0.6 to −6%, +3.8% |

No change in instructions, as the codegen check predicted; the time differences are the same size in the
controls.

## step14 (2026-11-17): named fields, macro records, `Data` from spans (baselines `trk-t0` → `trk-final`, Swift 6.4.4)

- **The Huffman entry's fields by name** (`HuffmanEntry.totalBitsField` and so on, Bytes' `BitField`): the decode
  loop went from 246 to 236 instructions (fewer moves), and inflate + CRC runs −2.8% (32 MB text, 247 → 240 M
  instructions) and −2.5% (2,000 small files, 238 → 232 M).
- **The central directory header as a `@BinaryRecord`** (`ZipRecords.swift`, with `DOSDate`/`DOSTime` and the
  extended timestamp's flags as `@BitFields`), read in one call: 4,887 → 4,907 K instructions (+0.4%), the same
  move as "Locate 2,000 payloads", whose code didn't change (layout). Name decoding dominates this parse.
- `LittleEndianBytesReader` throughout, `read(byteCount:)` taking the `UInt64` sizes directly (no `Int(clamping:)`),
  and `contents(of:)` appending chunks with Bytes' new `Data.append(_: RawSpan)` (BytesFoundation): unchanged.

## step15 (2026-11-17): arbitrary archives, unzip's options, one pool for every archive (baselines `nz-before` → `nz-after3`)

`nunzip` now reads what other tools write, takes Info-ZIP unzip's options, and extracts any number of archives
with one pool of workers that starts writing while the archives are still being planned.

**Formats** (`TestData/nativezip-formats`, made by `Tests/NativeZipTests/Fixtures/formats/make-fixtures.sh`
through `Tools/test-data fetch` with Python's `zipfile`, Info-ZIP `zip`, and `bsdtar`; every entry's CRC-32 comes
from the tool that wrote it):

- Methods: stored, deflated, **Deflate64** (`Inflater` in a second mode: a 64 KB window, length symbol 285 with 16
  extra bits, distance codes 30 and 31; its own `@inline(never)` copy of the symbol loop, which refills between the
  length and the distance), **bzip2** (the SDK's libbz2, `CBZip2` system-library target), **LZMA** (a decoder in
  Swift, `LZMADecoder.swift`, no `unsafe`, ~115 MB/s on text, level with `xz -d`), **xz** (Compression's
  `COMPRESSION_LZMA` stream). zstd (93), PPMd (98), and the 1980s methods (shrink, reduce, implode) are reported as
  unsupported (exit 81).
- Encryption: traditional PKWARE ("ZipCrypto", checked against the CRC's or, with a data descriptor, the time's high
  byte) and **WinZip AES** 128/192/256, AE-1 and AE-2 (CommonCrypto: PBKDF2-HMAC-SHA1, AES-ECB over little-endian
  counter blocks, the HMAC checked before anything is decrypted). Payloads are decrypted whole into a buffer the
  decoder owns (freed after entries over 64 MB). PKWARE's strong encryption is unsupported.
- Archives with data before them (self-extractors, `cat stub a.zip`): offsets are corrected by where the directory
  really is (`leadingByteCount`, Info-ZIP's "extra bytes at beginning" warning), also for ZIP64 records.
- Central directories holding more entries than their 16-bit count (wrapped past 65,535 without ZIP64 records).
- Names: Info-ZIP's Unicode path field (0x7075, used when its CRC matches the header's name), backslashes from
  MS-DOS/NTFS/VFAT hosts, macOS hosts' (19) Unix modes. Timestamps from the NTFS (0x000A) and old Info-ZIP Unix
  (0x5855) fields when there's no extended timestamp; UID/GID (0x7875, 0x5855) for `-X`.

**Extraction** (`ZipExtractor`):

- Unsafe names are made safe as Info-ZIP does instead of failing the whole extraction: a leading `/` and `..`
  components are removed, with its warnings.
- Entries that land on one item (the same name twice, or names a case-insensitive volume folds together) follow
  the overwrite policy against the earlier entry: the later replaces it (`-o`), or is skipped (`-n`), or the user is
  asked. Before, both were written concurrently.
- A failing entry no longer stops the others; failures are reported at the end with Info-ZIP's exit codes (2, 81
  unsupported, 82 password). Unreadable entries (unsupported method or encryption, no password) fail during planning,
  before they're announced.
- Setuid, setgid, and sticky bits are cleared unless `-K` (Info-ZIP's default; they were applied before).

**Options**: `-l -v -t -p -c -z -T`, `-f -u`, `-o -n`, `-j -C -L/-LL -D/-DD -X -K -q/-qq`, `-P` (or a prompt,
three tries, checked against the first encrypted entry), `-x`, `-d`; the archive may be a quoted wildcard, and
`.zip`/`.ZIP` are tried; `--jobs N`; `--zlib`. Several archives get Info-ZIP's per-archive headers and summary.

### Parallelism

`ZipExtractor.extract(maxConcurrency:stopOnFirstError:_:)` starts the workers, then runs the planning closure
(open archives, select entries, prompt, create directories, resolve collisions, report events). Each planned file
is queued at once: large ones (1 MB or more) largest first, small ones in order. Eight workers take anything; the
rest (up to `--jobs`, default all cores) take only large files, which keeps the measured width rule (8 for file
creation, one per large entry beyond that) without knowing the counts in advance. A file replacing one that's
already being written waits until the pool is done. Symbolic links follow every file, then directory metadata,
deepest level first, each level in parallel.

What was measured on the way (hyperfine, warm cache, output in a `.noindex` directory so Spotlight doesn't index
it, M3 Ultra, macOS 27.2.1):

- **Pool width** for small files (20,000 files of 1–8 KB): 4 workers 708 ms, 8 728 ms, 12 891 ms, 16 1,386 ms,
  24 2,192 ms; CPU time 2.3, 4.1, 6.1, 9.2, 12.9 s. For 2,000 files of 256 KB: 152, 115, 115, 129, 151 ms. File
  creation still caps out at about 8; kept.
- **Where small-file time goes** (Time Profiler, worker threads): `open` 45%, `write` 19%, `close` 13%, `futimens`
  11%, `fchmod` 7%, decoding about 2%. The times and mode now go in one `fsetattrlist` call: −6% CPU, wall within
  noise. Skipping timestamps entirely (`-DD`) saves 3%.
- **One large stored file** (1 GB): checksumming it whole and then writing it whole read it from memory twice
  (253 ms). In 8 MB pieces, each checksummed and then written while in cache: 180 ms. Writing the pieces in
  parallel gained nothing (1, 4, and 24 writers: 178–180 ms; the kernel serializes writes to one file), and copying
  into a shared mapping of the destination was slower (4 threads 246 ms, 24 threads 571 ms). Pieces, sequential.
- **Planning was serial and ahead of every write**: 60–73 ms for 20,000 entries. `FileJob` as a class (copies of the
  struct, which holds resilient `Date?`s, went through value witnesses), collision keys from the short relative
  path, and the directory cache remembering the last directory: 46–57 ms. Then overlapping it with the writes
  (above) took the rest off the wall clock.
- The CRC-32 of pipelined entries (compressed, 4 MB or more) moved from the decoding task to the writing task.

| Job | unzip | ditto | nunzip before | nunzip now | change |
|---|---|---|---|---|---|
| SDK headers (3,700 items) | 520 ms | 700 ms | 156 ms | **130 ms** | −17% |
| 20,000 files of 1–8 KB | 2,170 ms | 3,416 ms | 656 ms | **542 ms** | −17% |
| 2,000 files of 256 KB | 2,485 ms | 686 ms | 125 ms | **112 ms** | −10% |
| 512 MB of text, one entry | 2,282 ms | 324 ms | 272 ms | **259 ms** | −5% |
| 1 GB stored, one entry | 3,990 ms | 174 ms | 254 ms | **209 ms** | −18% |
| 16 archives, 1,000 files each | 3,973 ms | — | 953 ms (in turn) | **731 ms** | −23% |
| 8 archives, one 64 MB text file each | 2,285 ms | — | 339 ms (in turn) | **73 ms** | 4.6x |

(Means of 5–7 runs; run-to-run noise ±2–20 ms, more with the machine's load average of 3–4 at the time. "Before"
handled one archive per run, so several archives ran in a shell loop.) Trees match Info-ZIP's byte for byte,
with the same permissions and modification times.

What stays serial: one DEFLATE stream decodes on one core (the 512 MB entry: ~2 GB/s), and planning (now overlapped).
Splitting a single DEFLATE stream across cores (finding block boundaries and resolving back-references across
chunks, as rapidgzip does) is the next step for archives of one huge entry.

**Package benchmarks** (instructions; decoding unchanged):

| Benchmark | nz-before | nz-after3 | change |
|---|---|---|---|
| Inflate + CRC 32 MB text / raster (Bytes, zlib) | — | — | ±0.0% |
| Inflate + CRC 2,000 small files: Bytes | 232 M | 233 M | +0.4% (dispatch by method per entry) |
| Verify 2,000 small files (parallel) | 309 M | 315 M | +1.9% |
| Stored + CRC, Locate 2,000 payloads | — | — | ±0.0% |
| Parse central directory (2,000 entries) | 4,887 K | 6,038 K | +24% |
| Parse central directory: original ByteReader | 5,857 K | 6,390 K | +9% |

Parsing costs about 575 instructions more per entry for the larger `ZipEntry` (encryption, owner, host, DOS time;
the shared `makeEntry` is inlined into both parsers, hence the reference parser's rise too) and the new extra fields.
Reading Info-ZIP's 4-byte UID/GID directly, not byte by byte, took back 300 per entry (6,644 → 6,038 K). That's
0.6 ms to open a 2,000-entry archive.

## step16 (2026-11-18): parsing cost recovered, native encryption, streamed decryption, Zstandard (baselines `d2-start` → `d2-zip3`, Swift 6.4.4)

- **Parsing:** `ZipEntry` stores the DOS time as a `Double` (NaN for none) and the permission bits as a `UInt16`;
  `modificationDate` and `posixPermissions` are computed. The time conversion is out of line; `makeEntry` builds
  file types from octal constants. 6,062 → 4,297 K instructions for 2,000 entries (−29%), 342 → 189 µs.
- **Encryption in Swift, no CommonCrypto:** ZipCrypto (`TraditionalCipher`), WinZip AES (`WinZipAES`: PBKDF2-SHA1,
  HMAC-SHA1, AES-CTR with WinZip's little-endian counter) on BytesCrypto's AES (ARM's `aese`/`aesmc` through a C
  header, constant-time bitsliced S-box otherwise), SHA-1, HMAC, and PBKDF2. PBKDF2 runs 2.6x CommonCrypto's speed;
  AES-CTR equals it (`../Bytes/Benchmarks/RESULTS.md`).
- **Streamed decryption:** encrypted entries decrypt in pieces into a 256 KB staging buffer as the decompressor takes
  input (DEFLATE through BytesCompression's streaming decoder, bzip2, xz, Zstandard), or straight into the output
  buffer (stored): no entry is held whole in memory. AES checks the whole payload's MAC before any output. (Deflate64
  and LZMA, whose decoders read their whole input, still decrypt into one buffer.) The staging buffer and streaming
  decoder are made on the first encrypted entry: workers that never see one don't allocate them.
- **Zstandard (method 93):** BytesCompression's `ZstdDecoder` (1.12–1.45x libzstd 1.5.7's speed on Silesia; see
  `../Bytes/Benchmarks/RESULTS.md`). Entries up to 1 MB decode in one call straight into the output buffer (no window,
  no copy); larger or encrypted ones stream through the decoder's window. Tests: `zstd.zip`, a 5 MB entry, and the
  same ZipCrypto-encrypted (made by `make-fixtures.py`, which now writes ZipCrypto itself); `ppmd.zip` (method 98) is
  the unsupported method now.
- **Extraction:** `relativePath` has a fast path for clean names; claimed names hash ASCII case-folded without making
  strings (`ClaimKey`); a file's parent directory isn't re-created for consecutive files; the job queue and chunk
  hand-off use unsafe continuations behind a `Mutex`, one consumer task per entry instead of one per chunk.

Instructions and mallocs (exact); times are one run while other builds ran (±10%):

| Benchmark | d2-start | d2-zip3 | Change |
|---|---|---|---|
| Parse central directory (2,000 entries), instructions | 6,062 K | 4,297 K | −29% |
| Parse central directory, time | 342 µs | 189 µs | −45% |
| Locate 2,000 payloads, instructions | 3,377 K | 3,293 K | −2.5% |
| Verify 2,000 small files (parallel), instructions | 314 M | 266 M | −15% |
| Verify 2,000 small files (parallel), time | 6.0 ms | 2.7 ms | −56% |
| Extract 2,000 small files, mallocs | 38 K | 15 K | −61% (19 → 7.5 per file) |
| Open + extract 2,000 small files, instructions | 3,035 M | 2,907 M | −4.2% |
| Extract 32 MB text, mallocs | 400 | 267 | −33% (setup only) |
| Inflate + CRC (any), mallocs per iteration | 0 | 0 | — |

Zstandard against DEFLATE on the same 32 MB (the `zstd` command at level 3; DEFLATE from `/usr/bin/zip`, level 6):

| 32 MB | Inflate + CRC (Bytes) | Inflate + CRC (zlib) | Zstd + CRC |
|---|---|---|---|
| Text, instructions / time | 240 M / 13 ms | 218 M / 13 ms | 379 M / 18 ms |
| Raster, instructions / time | 138 M / 9.3 ms | 91 M / 11 ms | 141 M / 10 ms |

The synthetic text (30 words in random order) inflates unusually cheaply, 7.5 instructions a byte; zstd's 11.8 is in
line with its Silesia figures (dickens L3: 13.4, against libzstd's 14.9). Not measured here: zstd against DEFLATE on
real corpora; these fixtures may favor DEFLATE. `Zstd + CRC`'s 3 mallocs are the decoder's tables, window, and
input stash, made on the first zstd entry inside each measured sample (the benchmark creates its `ZipDecoder` there);
a probe decoding the entry 2 and 4 times in one process counted the same allocations (`Tools/runtime-count`).

## step17 (2026-11-22): every method in Swift (baselines `zipnative-old-{1,2}` → `zipnative-new-{1,2}`, M1 Max)

Every compression method now decodes with BytesCompression; the library and `nunzip` no longer link zlib, Compression,
or libbz2. Gone: NativeZip's own `Inflater` (DEFLATE and Deflate64) and `LZMADecoder`, the CBZip2 system-library
target, the zlib backend (`ZipDecoder.Backend`, `--zlib`, `backend:` parameters), and whole-payload decryption.

- DEFLATE and Deflate64: `DeflateDecoder(variant:)` and its new `decompress(_:into:historyCount:)`, which decodes
  straight into ZipDecoder's two buffers after the history copied to their front (as `Inflater` did).
- bzip2 (method 12): `BZip2Decoder.decompress(_:into:)`, streaming, output resumable mid-block (was libbz2).
- LZMA (14): `LZMADecoder` (raw LZMA1, streaming, 20 bytes of input at most to progress); NativeZip parses the 4-byte
  zip header and the properties. With the end-marker flag the decoder gets no size (the marker is required) and the
  output is capped at the entry's size.
- xz (95): `XZDecoder`, streaming (was Compression's `COMPRESSION_LZMA` stream).
- Encrypted entries of every method now stream through the 256 KB staging buffer (Deflate64 and LZMA used to be
  decrypted whole first): every decoder takes input split anywhere.
- The `zlib` benchmark rows now measure zlib's `inflate` and `crc32_z` directly (the backend is gone); the zlib
  extraction rows were dropped. New rows: `Inflate + CRC 32 MB text` and `Extract 32 MB text` for bzip2, LZMA, xz,
  and Deflate64 (the Deflate64 fixture is `text.zip`'s DEFLATE stream marked method 9: it has no 258-byte match, so it
  decodes the same either way).

Measured on the M1 Max (not comparable with the M3 Ultra rows above), HEAD's code with the new benchmark rows against
the new code, interleaved (old-1, new-1, old-2, new-2) on an otherwise idle machine. Instructions are exact; times are
p50 wall clock, the two rounds averaged.

| Benchmark | Instructions old → new | Change | Time old → new | Change |
|---|---|---|---|---|
| Inflate + CRC 32 MB text: bzip2 | 2,540 M → 1,534 M | −39.6% | 465 → 111 ms | −76% |
| Inflate + CRC 32 MB text: LZMA | 1,481 M → 1,334 M | −9.9% | 178 → 146 ms | −18% |
| Inflate + CRC 32 MB text: xz | 1,257 M → 1,352 M | +7.6% | 207 → 148 ms | −29% |
| Inflate + CRC 32 MB text: Deflate64 | 240 M → 237 M | −1.2% | 19 → 19 ms | 0 |
| Inflate + CRC 32 MB text: Bytes (DEFLATE) | 240 M → 236 M | −1.7% | 17 → 17 ms | 0 |
| Inflate + CRC 32 MB raster: Bytes | 138 M → 136 M | −1.4% | 12 → 11.5 ms | −4% |
| Inflate + CRC 2,000 small files: Bytes | 232 M → 232 M | 0 | 18.5 → 19 ms | (noise) |
| Extract 32 MB text: bzip2 | 2,568 M → 1,563 M | −39.1% | 476 → 114 ms | −76% |
| Extract 32 MB text: LZMA | 1,510 M → 1,364 M | −9.7% | 181 → 154 ms | −16% |
| Extract 32 MB text: xz | 1,287 M → 1,381 M | +7.3% | 212 → 153 ms | −28% |
| Extract 32 MB text: Deflate64 | 273 M → 268 M | −2.2% | 22 → 21 ms (2nd round) | −5% |
| Extract 8 archives of 64 MB text (one pool) | 4,383 M → 4,292 M | −2.1% | 164 → 133 ms | (±20%: parallel) |
| Zstd, stored, verify rows | unchanged | 0 | unchanged | — |

xz runs more instructions than Compression's liblzma and is still 29% faster (fewer mispredictions: Bytes' range
decoder takes bits from the borrow, see Bytes' RESULTS.md 2026-11-18). The cost is memory: LZMA and xz decode through a
sliding window of the dictionary plus as much room (an 8 MiB dictionary: a 16 MiB window, grown by doubling), so peak
resident memory for the one-entry rows went 26 → 58 MB (xz) and 35 → 52 MB (LZMA); bzip2 20 → 24 MB, DEFLATE
unchanged. Per writer, so an extraction of many large xz entries holds about 16 MiB per writer decoding one; a smaller
room trades memory for an extra copy of the dictionary per room's worth of output.

## step18 (2026-11-22): one `Decompressor`, the cleanups (baselines `unify-old-{1,2}` → `unify-new-{1,2}`, M1 Max)

HEAD (5f28068, step17) against the cleanups, two interleaved rounds on an otherwise idle machine, each tree with its
own benchmark sources (rows compared by name). Changes in NativeZip: `ZipDecoder` drives one `Decompressor` for every
method (unencrypted entries up to 1 MiB decode whole, DEFLATE with history into the output, the rest streamed);
ZipCrypto's cipher updates through `CRC32.updateRegister`; `extract(_:into: Destination)` and
`ZipExtractor.extract(into:)` (`ExtractionOptions.quarantine` gone: the `Destination` carries it); `RelaxedCounter`;
a symbolic link's AppleDouble merged into the link. Most of the gain is Bytes' DEFLATE loop (Bytes' RESULTS.md, same
date).

| Benchmark | Instructions old → new | Change (both rounds) | Time, round 1 / round 2 |
|---|---|---|---|
| Inflate + CRC 32 MB text: Bytes | 236 M → 147 M | −37.7% | 17 → 16 ms, both |
| Inflate + CRC 32 MB text: Deflate64 | 237 M → 148 M | −37.6% | 20 → 16 / 19 → 16 ms |
| Inflate + CRC 32 MB raster: Bytes | 136 M → 116 M | −14.7% | 12 → 11 ms, both |
| Inflate + CRC 2,000 small files: Bytes | 232 M → 162 M | −30.2% | 19 → 18 / 18 → 18 ms |
| Verify 2,000 small files (parallel): Bytes | 263 M → 192 M | −27.0% (mallocs 147 → 137) | 4.74 → 4.67 / 4.74 → 4.64 ms |
| Extract 32 MB text: Bytes (and progress, Deflate64) | 259–264 M → 173–175 M | −32.8 to −33.8% | 0 to −15% (Deflate64 −14 to −15%) |
| Extract 8 archives of 64 MB text (one pool) | 4,140–4,230 M → 2,780–2,800 M | −32.9 / −33.8% | 141 → 91 / 94 → 89 ms (parallel: ±20%) |
| Extract 2,000 small files: Bytes | 3,260 / 2,930 M → 2,990 / 2,880 M | −8.2 / −1.6% (kernel included) | 168 → 152 / 127 → 133 ms |
| Inflate + CRC / Extract 32 MB text: LZMA, xz | | −0.1 to +0.1% | −0.7 to −2.0% |
| Inflate + CRC / Extract 32 MB text: bzip2 | | 0 to +0.1% | −0.9 to −2.7% |
| Zstd, stored, central directory rows | | 0 to +0.4% | unchanged |
| zlib reference rows | 218 / 91 / 213 M | 0 | unchanged |

Memory: the LZMA window's room is capped and allocated once, so the 32 MB entries' peak resident memory fell from
52–60 MB to 30–33 MB (`Inflate + CRC … LZMA` 52 → 30 MB, xz 58 → 30–31 MB; `Extract … LZMA` 54 → 33 MB, xz 60 → 33 MB),
and their mallocs 8 → 2 (`Extract`: 111–112 → 105–106). The step17 note's 16 MiB per writer decoding an xz entry is now
at most 4 MiB of room beyond the dictionary.

DEFLATE in NativeZip now runs fewer instructions than zlib in the same harness on text (147 M against 218 M for 32 MB)
and more on raster (116 M against 91 M: zlib's long-run path is cheaper), and is faster on both (16 against 18 ms for
text, 11 against 13 ms for raster).

New rows, on the new side only (no old value): `Inflate + CRC 32 MB text: ZipCrypto` (241 M, 55–56 ms), `…: AES-256`
(181 M, 20 ms), and `Decrypt + CRC 32 MB text: ZipCrypto, stored` (493 M, 201 ms). Against a run of the old cipher
during the work (instructions, one round), `CRC32.updateRegister` cut ZipCrypto stored 40.6% and deflated 16.9%.

## step19 (2026-11-22, late): names (baselines `pass2-old-{1,2}` → `pass2-new-{1,2}`, M1 Max)

HEAD (425420e) against the working tree, two interleaved rounds of the `Extract …`, `Verify 2,000 small files
(parallel): Bytes`, and `Parse central directory` rows. NativeZip's own changes are names: `ZipExtractionOptions`,
`ZipExtractionFailure`, `ZipExtractionEvent` (were `ExtractionOptions`, …, which clashed with Disk's in clients importing
both), and Disk's Boolean names for the options (`restoresTimestamps`, `restoresDirectoryTimestamps`, `restoresOwnership`,
`keepsSpecialBits`, `restoresLinkTimestamps`); `NonisolatedNonsendingByDefault` in the test and benchmark targets. What
moved came from below:

| Benchmark | Old → new, both rounds |
|---|---|
| Every `Extract` row | mallocs −10 to −11 (Disk's writer counters in one allocation: 32 MB rows 116 → 105, 2,000 files 2,297 → 2,287) |
| Extract 32 MB text: LZMA, xz | instructions +5.7% (1.36 → 1.44 G); time 150 → 145–147 ms (−2.0 to −3.3%; Bytes' LZMA change) |
| Extract 32 MB text: Bytes, Deflate64, Zstd | instructions 0 to +0.6%, times unchanged |
| Extract 2,000 / 20,000 small files | instructions −7 to +4% both ways (kernel included), no consistent direction |
| Extract 8 archives of 64 MB text (one pool) | 2.88 → 2.77 G (−3.5%); 158 → 102 / 103 → 90 ms (round 1's old sample an outlier; parallel rows ±20%) |
| Parse central directory | +0.2% |

## step20 (2026-11-23): typed, composed errors (baselines `zip-errors-before` → `zip-errors-after`, `zip-errors-after-groups`, M1 Max, under load)

Every `throws` in NativeZip and nunzip is typed (`ZipError`, or `ZipContentsError<Failure>` for a reading body with
errors of its own); Disk's, the decoders' (`BytesError`), and cancellation are cases of `ZipError` rather than `any
Error` or `corruptData`. `zip-errors-before` is HEAD (1420f8f) with its own Disk and Bytes, run from a `git archive` copy
(the working tree's Disk changed its error API, which the old NativeZip doesn't build against); the extraction rows
therefore include Disk's own changes. `swift_allocError` call sites in the NativeZip target: 62 in 30 functions → 0
(`Tools/calls --target NativeZipArchive NativeZip '.*' --callee swift_allocError`).

| Benchmark | Instructions | Mallocs |
|---|---|---|
| Every `Inflate + CRC 32 MB`, `Decrypt + CRC`, `Zstd + CRC` row | 0.0% | unchanged |
| Inflate + CRC 2,000 small files: Bytes | 161.567 → 161.560 M (min) | 3 → 3 |
| Parse central directory (2,000 entries) | +0.2% (4.297 → 4.305 M, includes `open`/`mmap`) | unchanged |
| Verify 2,000 small files (parallel): Bytes | 0.0% | 137 → 137 |
| Extract 32 MB text: Bytes | 175 → 176–177 M (kernel included; samples 171–180 M) | 105 → 105 |
| Extract 2,000 small files (1 worker) | −1.6% (kernel included) | unchanged |

Two costs found and removed on the way:
- Reading through one generic loop for both `contents` overloads (`readContents`, `beginEntry`/`nextChunk` inline in
  the caller) ran 415 more instructions per small entry (161.57 → 162.40 M): the `ZipError` overload keeps the
  decoder's own `decode` loop, typed; only the generic overload uses `readContents`.
- The non-throwing `withDiscardingTaskGroup` and `withTaskGroup` each cost mallocs the throwing ones don't: verify
  137 → 147 per call (one per worker, 10 cores), a large entry's overlapped decode 105 → 106. Both use the throwing
  groups with `try?` (children return their errors as values; the groups' `any Error` is never made).

## The parsing plan (2026-12-06, M3 Ultra, Swift 6.4.4; baselines `pr-1206-before` → `parsing-1206-after`)

The 2026-12-06 parsing work, item B2's zip part: the `ByteReader` control deleted (its two rows,
`entriesUsingByteReader(of:)`, `payloadCountUsingByteReader(of:)`; `payloadCount(of:)` is now `package`), signatures
through the records' `hasMagic`, extra-field IDs as an enum, flags as `BitFlag`s, `readSizedID` through `read(UInt64.self,
byteCount:)`, AppleDouble detection through Disk's `hasMagic`, entries' errors located at their file offset, and DOS
times without `Calendar` per entry (`DOSTimes.swift`).

| Row | Instructions | Mallocs |
|---|---:|---:|
| Parse central directory (2,000 entries) | 4,280 K → 4,395 K (+2.7%) | 2,290 → 2,290 |
| Locate 2,000 payloads | 3,269 K → 3,269 K | 0 → 0 |

- The parse's +2.7% is the entry loop's (31 → 34 instructions: the entry's start saved for located errors) and the
  wrapped-count loop's (37 → 44: `hasMagic` on `remainingBytes` instead of a `peek`).
- **DOS times** (archives without extended timestamps: Windows', `zip -X`): `Calendar.date(from:)` cost 4,500–6,500
  instructions a time (a probe; an entry's whole parse is about 2,200). Now days-from-civil minus an offset cached for
  the stretch between the time zone's transitions, 26 hours in from each end: about 40 K instructions once per parse,
  then about 115 a time; fields out of range and times near a transition still go to `Calendar`. Same results as
  `Calendar` across every transition from 2008 to 2025 at 30-minute steps in 10 time zones (and 1980–2107 in the bulk
  set). The benchmark fixtures carry extended timestamps (`zip -qr`), so no row reaches this path: a `zip -X` fixture
  would measure it. Also fixed: DOS years were read in `Calendar.current`, wrong under a non-Gregorian system
  calendar.

## API additions (2026-12-06, M3 Ultra, Swift 6.4.4; baselines `parsing-1206-after` → `api-additions-1206`)

The `zip -X` fixture (`Fixtures.smallFilesDOSTimes`, made on first use from the small files): the same 2,000 entries
without extra fields, so every time comes from its DOS fields. Rows from one run, beside another package's
benchmarks: times are rough.

| Row | Instructions | Mallocs | Time |
|---|---:|---:|---:|
| Parse central directory (2,000 entries), UT and ux fields | 4,407 K (4,395 K before) | 2,290 | 196 µs |
| Parse central directory (2,000 entries, DOS times only) | 4,325 K | 2,294 | 208 µs |
| Locate 2,000 payloads | 3,271 K (3,269 K) | 0 | 200 µs |

- The DOS converter costs no more than parsing the extended-timestamp field it replaces (−2% instructions, with the
  extra fields' parsing gone too). The 4 extra mallocs per parse (per archive, not per entry) weren't traced; the
  converter's calendar setup is the likely source (`Tools/allocations` would say).
- The ZIP64 locator and record are read with `RawSpan.read(_:at:)` (no cursor; errors as `seek`), and the
  `hasMagic` checks at data-given offsets with `RawSpan.bytes(from:)`, which replaced the private helper. No row
  reaches ZIP64.

## Parallel cycles per instruction (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The check NativeRar's verification needed (`NativeRar/RESULTS.md`, "Parallel verification's contended reference
counts"): `TestData/sdk-shaped/sdk-ditto.zip` (5,933 files) in one process looping, `/usr/bin/time -l`.

| Work (rounds) | Threads | Wall | User | Sys | Instructions | Cycles | Cycles/instruction |
|---|---|---|---|---|---|---|---|
| verify (20) | 1 | 1.32 s | 1.28 s | 0.02 s | 10.6 G | 4.7 G | 0.449 |
| | default | 0.08 s | 1.51 s | 0.08 s | 10.8 G | 5.3 G | 0.493 |
| extract (3) | 1 | 1.60 s | 0.24 s | 1.33 s | 18.3 G | 5.7 G | 0.310 |
| | default | 0.81 s | 0.28 s | 2.61 s | 19.9 G | 10.4 G | 0.522 |

Nothing to fix: `sample` stacks of the parallel verification (17 K thread samples) and extraction (16 K) hold 3 and 4
samples in `swift_retain`/`swift_release`. Verification is within 10% of one thread; extraction's extra cycles are the
kernel's (sys time doubles: APFS creating files in parallel), user time +17%.

## Allocations per extraction, now gated (2026-12-21; Apple M3 Ultra 24P+8E, macOS 27.3.1, Swift 6.4.4)

Disk starts its writers as files need them (`Disk/RESULTS.md`, 2026-12-21), and a task's async frames share one slab.
Mallocs:

| Archive | Before | After |
|---|--:|--:|
| 2,000 files | 724 | 553 |
| The SDK, ditto's ZIP (5,933 files) | 1,447 | 954 |
| The SDK, `zip -ry` | 1,141 | 954 |
| Eight archives at once | 427 | 316 |
| One file | 77 | 67 |

package-benchmark can't keep a threshold for a name with spaces, so ZIP had none. The new `Allocations-*` rows
(`Open-2000`, `Verify-2000`, `Extract-one-file`, `Extract-2000-files`, `Extract-sdk-ditto`) have them, in `Thresholds/`:
3, 169, 69, 556, and 954.

Parsing 2,000 entries with extended times, recorded at +3.2% on 2026-12-16 (1.80 → 1.86 M instructions), reads 1.77 M.

## Cold archives (2026-12-22; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (145.7 MB of Silesia files as one entry; Disk's shared read-ahead, `Disk/RESULTS.md`, same date):

| Archive | Command | Cold | Warm |
|---|---|---:|---:|
| Stored | expand | 258 → 45 (−83%) | 32 → 32 |
| | test | 168 → 29 (−83%) | 17 → 17 |
| | cat | 169 → 30 (−82%) | 17 → 18 |
| Deflated | expand | 247 → 149 (−40%) | 142 → 143 |
| | test | 180 → 134 (−26%) | 132 → 132 |
| AES-256, deflated | expand | 257 → 206 (−20%) | 211 → 212 |
| Stored, 7 volumes | expand | 261 → 42 (−84%) | 37 → 37 |
| The SDK, ditto's (5,933 files) | expand | 179–184 → 171–179 (noise) | 169 → 167 |
| | test | 19 → 16 (−15%) | 12 → 12 |

The writer asks for each entry's place in the file, the decoder for the rest of a large one's as it goes (`ZipDecoder.follow`,
`readOn`); an AES entry's authentication pass and a stored entry's checksum before `body` are cut where there's more to ask
for. With every entry selected all of it is one read-ahead over the file, else each entry of 1 MiB and more its own.

Warm, `test` retires 151.1 → 151.9 M instructions stored and 1,077.0 → 1,078.0 M deflated. Extractions of many files allocate less
(2,000 files 500 → 476, split 500 → 475, the SDK 778 → 755; not traced), and the thresholds follow.
