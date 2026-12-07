# Native7z: results

7z extraction in Swift (Writeups/Archives-Plan-2026-11-27.md, step 6): the container, every coder 7-Zip writes but
its experimental ones, and extraction through Disk. M1 Max, macOS 27.2, Xcode 27.3's toolchain (Swift 6.4), 7-Zip
26.06 (Homebrew's `7zz`) as the reference.

**Times here are provisional**: other agents were building and benchmarking throughout (load averages 20–120 on 10
cores), so walls moved 2x between identical runs. Instructions, CPU time, mallocs, and the comparisons with 7-Zip's
output are what this record stands on; the times are to be taken again on an idle machine.

## What's there

| Part | Files | Notes |
|---|---|---|
| Container | `HeaderParser.swift`, `Database.swift`, `SevenZipArchive.swift` | Signature header (its CRC), the next header (its CRC), plain or encoded (any coder chain, encrypted with 7zAES too); archive properties skipped; streams info (pack, unpack: folders, coders, bindings, packed inputs; substreams: counts, sizes, CRCs); files info (empty streams, empty files, anti items, UTF-16LE names, three times, attributes with the Unix extension, `kDummy` and unknown properties skipped) |
| Coders | `CodecStreams.swift`, `PPMd.swift`, `Filters.swift`, `BCJ2.swift`, `AES.swift`, `Streams.swift`, `FolderDecoder.swift` | Copy, LZMA, LZMA2, Deflate, Deflate64, BZip2 (BytesCompression's decoders), PPMd (variant H with 7-Zip's range coder, ported from `Ppmd7.c`/`Ppmd7Dec.c`), BCJ (x86), BCJ2, ARM, ARMT, ARM64, PPC, SPARC, IA64, RISCV, Delta, Swap2, Swap4, 7zAES (SHA-256 key derivation, AES-256-CBC with ARM's `aesd`/`aesimc`) |
| Extraction | `Extraction.swift`, `ContentSource.swift`, `Segments.swift`, `Verification.swift` | Disk's `Extraction.run`: small single-file folders decoded by the writers; solid folders and large files' folders by folder workers, each folder (and each LZMA2 block) in parallel, into chunks the writers write as they arrive; stored (Copy) folders written from the mapping |

Refused, each with an error naming it: multi-volume archives (`.7z.001`: `multiVolumeUnsupported`), coders 7-Zip itself
doesn't have or marks experimental (Zstandard, Brotli, LZ4 from the forks; AES256CBC; Rar's: `unsupportedMethod(id,
entry)` with 7-Zip's name for the ID), coders with several outputs, header data kept in additional streams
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
| `ArchiveTests` | Listings as 7-Zip's (paths, sizes, CRCs, kinds); entries read alone; link targets; encrypted headers (no password, wrong password: `incorrectPassword("header")`); encrypted data (lists without a password, `needsPassword`, `checkPassword()`), multi-volume refused, anti items, an empty archive |
| `ExtractionTests` | Every fixture against 7-Zip's tree; few writers and decoders with a pool of two chunks; segments reserving in order (64 KiB chunks, a segment per LZMA2 block, pools of 2–8 chunks); no password and a wrong one (every entry a password failure); a damaged stored file (its CRC fails, it's removed, the rest extracted; stopping at it throws); cancellation at 0, 2, and 10 ms; anti items skipped; every fixture verified |
| `HostileTests` | Headers made by hand: a valid one; coder loops (left unreachable: refused); bindings to inputs and coders that don't exist; 2^30 folders and files, a 1 TiB pack stream, a 2^62 Copy folder, a 2^50 LZMA folder, 65 coders, a million inputs, an unknown method (named) |
| `DamageTests` | Every 300th cut of five small archives fails to open; every byte of them flipped: it fails to open, or verifying finds the damage, or every entry reads the same (padding) |
| `AESTests` | FIPS 197's vectors (128-, 192-, 256-bit keys), hardware and portable; CBC over 1–40 blocks against BytesCrypto's encryption |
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
`Writeups/Archives-Plan-2026-11-27.md`):** A 1.05 s against `7zz x` 2.22 (non-solid 1.22 against 3.96), B 94 ms ± 14%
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
| Verify-aes | 166 M | 22 | LZMA2 and AES-256-CBC, the key derived once (7zz: 166 M) |
| Verify-filter-bcj2 | 35 M | 35 | 7zz: 49 M |
| Verify-filter-bcj / arm64 / delta4 | 33 / 24 / 38 M | 20–21 | |

Thresholds (`Thresholds/Native7zBenchmarks.Extract-*`): mallocs at the 1,000- and 4,000-file rows' counts, ±8.

### Hot loops

- PPMd's decoder: its tables were arrays stored in the decoder, and every write checked their uniqueness (a call each:
  256 for every escape's mask reset, `_ArrayBuffer._consumeAndCreateNew` on the cold path); in one allocation of their
  own written through pointers (`RawTable`), `Tools/calls` finds no call in `decodeSymbol`, `updateModel`, `rescale`,
  or `createSuccessors` but each other and `memmove` (units moved). 1.26x 7-Zip's instructions on the sample tree.
- Filters: `Tools/loops`: ARM64's loop is vectorized by LLVM (128-bit with lane moves), the x86 converter's scan for
  E8/E9 is 14 instructions a byte (a vector scan is left for later: BCJ isn't on any default path).
- The extraction paths: no `swift_allocObject` in planning, a writer's decode, or a chunk's write in the steady state
  (the benchmarks' mallocs); the coder objects of a folder like the last are reused, properties read in place, 7zAES's
  key and decryptor kept for a folder with the same properties. BCJ2's bit models moved out of an array the same way
  (`Tools/calls`: no uniqueness checks left in `decodeBit`).

## Step 7 (2026-11-28): an archive's own duplicates through Disk (baselines `step7-before` → `step7-after`)

`Writeups/Leftovers-Plan-2026-11-27.md`, decisions 2, 5, 6. M1 Max, other agents building throughout: instructions and
mallocs only.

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

`Writeups/Bytes-Parsing-Plan-2026-12-06.md`, item B2: the signature header as a `@BinaryRecord` (its start-header CRC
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

## Open

- Times on an idle machine, and Archive Utility on the same archives.
- The SDK-shaped row's 10 K mallocs (about 1.6 per item, where the small-file rows have none per entry): attribute them.
- A raw LZMA2 format in BytesCompression (`DecompressionFormat.lzma2(dictionarySize:)`): the xz framing costs two CRCs
  and a header parse per folder (A without solid mode: 19,443 of them, part of its +8% instructions), and whole-buffer
  decoding of blocks straight into chunks would save the window's copy.
- PPMd at 1.26x 7-Zip's instructions; raw LZMA's streaming decoder at 1.3x on random bytes (BytesCompression's).
- x86's BCJ scan: a vector search for E8/E9.
- Large files are written through Disk's streamed writes, not `beginLargeFile` pieces: a piece source has no way to
  fail its file after the last piece (the CRC), which a whole-file job's `write` has.
- The pool's reservation order has no test that fails without it (the race needs a preemption between a worker's claim
  and its reservation).
